import AppKit
import Carbon
import SwiftUI

// T3 Code's floating layers (ui/select.tsx, ui/menu.tsx, ui/popover.tsx). They are drawn inside the window, like
// the web app's portals, with the dropdown-glass surface, instead of AppKit menus and arrowed popovers.
//
//     Button { open.toggle() } label: { ... }
//         .t3Popup(isPresented: $open, placement: .init(align: .end)) {
//             T3Menu(items: [.item("Rename") { rename() }, .separator, .item("Delete", destructive: true) { delete() }],
//                    dismiss: { open = false })
//         }
//
// A popup shows in the nearest `t3PopupHost()` above its trigger. Each window root and each sheet needs one.
// Without a host the popup falls back to a system popover.
//
// Right-click context menus stay native (`contextMenu`): T3 Code's desktop app shows them through Electron's
// native menu too (localApi.contextMenu.show → desktopBridge.showContextMenu).

// MARK: Placement

/// Where a popup sits against its trigger, after Base UI's Positioner (side, align, sideOffset, alignOffset).
struct T3PopupPlacement: Equatable {
    enum Side { case bottom, top, leading, trailing }
    enum Align { case start, center, end }

    var side: Side = .bottom
    var align: Align = .center
    var sideOffset: CGFloat = 4
    var alignOffset: CGFloat = 0
    /// `min-w-(--anchor-width)`: the popup is at least as wide as its trigger.
    var matchesAnchorWidth = false
    /// Added to the trigger's width for `matchesAnchorWidth`.
    var extraMinWidth: CGFloat = 0
    /// Base UI's `alignItemWithTrigger`: the menu row with this index lies over the trigger, with its text on
    /// the trigger's text, when the window has room for that; otherwise the popup goes to `side`.
    var alignedItem: Int?
    /// Where the trigger's text starts from its leading edge, for `alignedItem`.
    var alignedTextInset: CGFloat = 9

    /// Space kept between a popup and the window edge (Base UI's default collisionPadding).
    static let collisionPadding: CGFloat = 5

    /// The popup's frame in the host. It flips to the other side when the chosen one is too small and the other
    /// has more room, slides along the edge to stay inside the host, and shrinks to the room that is left.
    /// A popup that cannot shrink slides over its trigger instead.
    /// `measure` returns the popup's size for a proposal; nil dimensions ask for the ideal size.
    func frame(anchor: CGRect, in container: CGSize, measure: (ProposedViewSize) -> CGSize) -> CGRect {
        let pad = Self.collisionPadding
        let maxWidth = max(0, container.width - pad * 2)
        let maxHeight = max(0, container.height - pad * 2)
        let ideal = measure(.unspecified)
        if let alignedItem {
            let width = min(ideal.width, maxWidth)
            let y = anchor.midY - T3Menu.padding - (CGFloat(alignedItem) + 0.5) * T3Menu.rowHeight
            if y >= pad, y + ideal.height <= container.height - pad {
                let x = anchor.minX + alignedTextInset - T3Menu.padding - T3Menu.rowInset
                return CGRect(x: min(max(pad, x), max(pad, container.width - pad - width)), y: y,
                              width: width, height: ideal.height)
            }
        }
        switch side {
        case .bottom, .top:
            let below = container.height - pad - (anchor.maxY + sideOffset)
            let above = anchor.minY - sideOffset - pad
            var placeBelow = side == .bottom
            if ideal.height > (placeBelow ? below : above), (placeBelow ? above : below) > (placeBelow ? below : above) {
                placeBelow.toggle()
            }
            let room = max(0, placeBelow ? below : above)
            let width = min(ideal.width, maxWidth)
            var size = CGSize(width: width, height: ideal.height)
            if ideal.height > room || ideal.width > maxWidth {
                // A popup that cannot shrink keeps its size and slides over the trigger instead of leaving the window.
                size = measure(ProposedViewSize(width: width, height: min(ideal.height, room)))
                size = CGSize(width: min(size.width, maxWidth), height: min(size.height, maxHeight))
            }
            let x: CGFloat = switch align {
            case .start: anchor.minX + alignOffset
            case .center: anchor.midX - size.width / 2 + alignOffset
            case .end: anchor.maxX - size.width - alignOffset
            }
            let y = placeBelow ? anchor.maxY + sideOffset : anchor.minY - sideOffset - size.height
            return CGRect(x: min(max(pad, x), max(pad, container.width - pad - size.width)),
                          y: min(max(pad, y), max(pad, container.height - pad - size.height)),
                          width: size.width, height: size.height)
        case .leading, .trailing:
            let after = container.width - pad - (anchor.maxX + sideOffset)
            let before = anchor.minX - sideOffset - pad
            var placeAfter = side == .trailing
            if ideal.width > (placeAfter ? after : before), (placeAfter ? before : after) > (placeAfter ? after : before) {
                placeAfter.toggle()
            }
            let room = max(0, placeAfter ? after : before)
            var size = CGSize(width: ideal.width, height: min(ideal.height, maxHeight))
            if ideal.width > room || ideal.height > maxHeight {
                size = measure(ProposedViewSize(width: min(ideal.width, room), height: min(ideal.height, maxHeight)))
                size = CGSize(width: min(size.width, maxWidth), height: min(size.height, maxHeight))
            }
            let y: CGFloat = switch align {
            case .start: anchor.minY + alignOffset
            case .center: anchor.midY - size.height / 2 + alignOffset
            case .end: anchor.maxY - size.height - alignOffset
            }
            let x = placeAfter ? anchor.maxX + sideOffset : anchor.minX - sideOffset - size.width
            return CGRect(x: min(max(pad, x), max(pad, container.width - pad - size.width)),
                          y: min(max(pad, y), max(pad, container.height - pad - size.height)),
                          width: size.width, height: size.height)
        }
    }
}

// MARK: Host

/// One open popup, handed from its trigger up to the host.
struct T3PopupEntry: Identifiable {
    let id: AnyHashable
    let anchor: Anchor<CGRect>
    let placement: T3PopupPlacement
    /// A click outside closes the popup without reaching what is under it.
    let hasBackdrop: Bool
    /// False for a hover card: it takes no clicks, and Escape and the window's keys pass it by.
    var takesInput = true
    let dismiss: () -> Void
    let content: AnyView
}

struct T3PopupKey: PreferenceKey {
    static let defaultValue: [T3PopupEntry] = []
    static func reduce(value: inout [T3PopupEntry], nextValue: () -> [T3PopupEntry]) {
        DiagnosticActivity.shared.count("T3PopupKey.reduce")
        value += nextValue()
    }
}

private struct T3PopupHostedKey: EnvironmentKey { static let defaultValue = false }
private struct T3PopupDepthKey: EnvironmentKey { static let defaultValue = 0 }

extension EnvironmentValues {
    /// True below a `t3PopupHost()`.
    var t3PopupHosted: Bool {
        get { self[T3PopupHostedKey.self] }
        set { self[T3PopupHostedKey.self] = newValue }
    }

    /// 0 in the window, 1 inside a popup, 2 inside a popup opened from a popup.
    var t3PopupDepth: Int {
        get { self[T3PopupDepthKey.self] }
        set { self[T3PopupDepthKey.self] = newValue }
    }
}

extension View {
    /// Shows the T3 popups opened below this view, over it. Put it on a window's root view and on each sheet's root.
    func t3PopupHost() -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3PopupHost")
        return modifier(T3PopupHost())
    }

    /// Shows `content` beside this view while `isPresented` is true. Escape and, with `backdrop`, a click
    /// outside set it back to false, unless `dismissDisabled` (work in the popup is under way).
    /// `content` draws its own surface (`T3Menu` does; see `t3PopupSurface`).
    func t3Popup<Popup: View>(isPresented: Binding<Bool>, placement: T3PopupPlacement = T3PopupPlacement(),
                              backdrop: Bool = true, dismissDisabled: Bool = false,
                              @ViewBuilder content: @escaping () -> Popup) -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3Popup")
        return modifier(T3PopupModifier(isPresented: isPresented, placement: placement, backdrop: backdrop,
                                 dismissDisabled: dismissDisabled, popup: content))
    }

    /// `t3Popup` for an optional item, like `popover(item:)`.
    func t3Popup<Item, Popup: View>(item: Binding<Item?>, placement: T3PopupPlacement = T3PopupPlacement(),
                                    backdrop: Bool = true, dismissDisabled: Bool = false,
                                    @ViewBuilder content: @escaping (Item) -> Popup) -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3Popup")
        return t3Popup(isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
                placement: placement, backdrop: backdrop, dismissDisabled: dismissDisabled) {
            if let current = item.wrappedValue { content(current) }
        }
    }

    /// The floating surface of T3 Code's popups: glass fill, hairline border, radius 8 and the dropdown shadow.
    func t3PopupSurface(radius: CGFloat = 8) -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3PopupSurface")
        return modifier(T3PopupSurface(radius: radius))
    }

    /// T3 Code's hover cards (a glass Tooltip or a PreviewCard): `content` shows beside this view once the pointer
    /// has rested on it for `delay`, and goes when the pointer leaves. The card takes no clicks or keys and draws
    /// its own surface. Without a `t3PopupHost()` above, nothing shows.
    func t3HoverCard<Card: View>(placement: T3PopupPlacement, delay: Duration = .milliseconds(200),
                                 @ViewBuilder content: @escaping () -> Card) -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3HoverCard")
        return modifier(T3HoverCardModifier(placement: placement, delay: delay, card: content))
    }
}

private struct T3HoverCardModifier<Card: View>: ViewModifier {
    let placement: T3PopupPlacement
    let delay: Duration
    let card: () -> Card
    @State private var hovering = false
    @State private var shown = false
    @Namespace private var id
    @Environment(\.t3PopupHosted) private var hosted

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3HoverCardModifier.body")
        content
            .onHover { inside in
                hovering = inside
                if !inside { shown = false }
            }
            .task(id: hovering) {
                guard hovering else { return }
                try? await Task.sleep(for: delay)
                if !Task.isCancelled, hovering { shown = true }
            }
            .transformAnchorPreference(key: T3PopupKey.self, value: .bounds) { entries, anchor in
                guard hosted, shown else { return }
                entries.append(T3PopupEntry(id: id, anchor: anchor, placement: placement, hasBackdrop: false,
                                            takesInput: false, dismiss: { shown = false }, content: AnyView(card())))
            }
    }
}

private struct T3PopupHost: ViewModifier {
    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3PopupHost.body")
        content
            .environment(\.t3PopupHosted, true)
            .overlayPreferenceValue(T3PopupKey.self) { entries in
                if !entries.isEmpty { T3PopupLayers(entries: entries) }
            }
            // Shown here, so a host further out does not show them again.
            .transformPreference(T3PopupKey.self) { $0.removeAll() }
    }
}

private struct T3PopupModifier<Popup: View>: ViewModifier {
    @Binding var isPresented: Bool
    let placement: T3PopupPlacement
    let backdrop: Bool
    let dismissDisabled: Bool
    let popup: () -> Popup
    @Namespace private var id
    @Environment(\.t3PopupHosted) private var hosted

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3PopupModifier.body")
        if hosted {
            content.transformAnchorPreference(key: T3PopupKey.self, value: .bounds) { entries, anchor in
                guard isPresented else { return }
                entries.append(T3PopupEntry(id: id, anchor: anchor, placement: placement, hasBackdrop: backdrop,
                                            dismiss: { if !dismissDisabled { isPresented = false } },
                                            content: AnyView(popup())))
            }
        } else {
            content.popover(isPresented: $isPresented, arrowEdge: placement.side == .top ? .top : .bottom) {
                popup().interactiveDismissDisabled(dismissDisabled)
            }
        }
    }
}

private struct T3PopupLayers: View {
    let entries: [T3PopupEntry]
    @Environment(\.t3PopupDepth) private var depth

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3PopupLayers.body")
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                ForEach(entries) { entry in
                    let anchor = proxy[entry.anchor]
                    if entry.hasBackdrop {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { entry.dismiss() }
                            .accessibilityHidden(true)
                    }
                    T3PopupLayout(anchor: anchor, placement: entry.placement) {
                        entry.content
                            .frame(minWidth: entry.placement.matchesAnchorWidth
                                   ? anchor.width + entry.placement.extraMinWidth : nil, alignment: .leading)
                    }
                    .allowsHitTesting(entry.takesInput)
                    .background {
                        if entry.takesInput {
                            T3PopupMarker(depth: depth + 1, escape: entry.dismiss)
                                .frame(width: 0, height: 0)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .environment(\.t3PopupDepth, depth + 1)
        // Popups opened from inside a popup show over it.
        .modifier(T3PopupHost())
    }
}

private struct T3PopupLayout: Layout {
    let anchor: CGRect
    let placement: T3PopupPlacement

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        DiagnosticActivity.shared.count("T3PopupLayout.sizeThatFits")
        return proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        DiagnosticActivity.shared.count("T3PopupLayout.placeSubviews")
        guard let popup = subviews.first else { return }
        let frame = placement.frame(anchor: anchor, in: bounds.size) { popup.sizeThatFits($0) }
        popup.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(frame.size))
    }
}

// MARK: Keys

/// Marks an open popup in its window and closes it on Escape.
///
/// While a popup is open, `WindowKeyMonitor`s outside it stay quiet, so Escape closes the popup and not the
/// dialog or settings screen under it.
private struct T3PopupMarker: NSViewRepresentable {
    let depth: Int
    let escape: () -> Void

    final class Coordinator {
        var monitor: Any?
        var escape: () -> Void
        init(escape: @escaping () -> Void) { self.escape = escape }
    }

    func makeCoordinator() -> Coordinator { Coordinator(escape: escape) }

    func makeNSView(context: Context) -> T3PopupMarkerView {
        DiagnosticActivity.shared.count("T3PopupMarker.makeNSView")
        let view = T3PopupMarkerView()
        view.depth = depth
        T3PopupStack.register(view)
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak coordinator] event in
            guard let view, let window = view.window, event.window === window,
                  Int(event.keyCode) == kVK_Escape, T3PopupStack.depth(in: window) == view.depth,
                  (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return event }
            coordinator?.escape()
            return nil
        }
        return view
    }

    func updateNSView(_ view: T3PopupMarkerView, context: Context) {
        DiagnosticActivity.shared.count("T3PopupMarker.updateNSView")
        view.depth = depth
        context.coordinator.escape = escape
    }

    static func dismantleNSView(_ view: T3PopupMarkerView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("T3PopupMarker.dismantleNSView")
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

final class T3PopupMarkerView: NSView {
    var depth = 0
}

/// The popups open right now, found through their marker views so a popup that went away never counts.
enum T3PopupStack {
    private static let markers = NSHashTable<T3PopupMarkerView>.weakObjects()

    static func register(_ view: T3PopupMarkerView) { markers.add(view) }

    /// Depth of the innermost popup open in `window`; 0 when none is.
    static func depth(in window: NSWindow) -> Int {
        markers.allObjects.filter { $0.window === window }.map(\.depth).max() ?? 0
    }
}

// MARK: Surface

struct T3PopupSurface: ViewModifier {
    var radius: CGFloat = 8
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3PopupSurface.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let shape = RoundedRectangle(cornerRadius: radius)
        content
            .background(palette.dropdownGlass, in: shape)
            .background(.ultraThinMaterial, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
            // shadow-[0_16px_40px_-18px_rgb(0_0_0/55%)], dark 0_18px_44px_-18px at 80%: the negative spread
            // keeps the shadow under the card instead of around it.
            .background {
                // The shadow of a box 18pt smaller, as the negative spread asks. A box shadow is not drawn under
                // its box, so only the part outside the card is kept and nothing shows through the glass.
                shape.inset(by: 18)
                    .fill(Color.black)
                    .shadow(color: .black.opacity(palette.isDark ? 0.8 : 0.55), radius: palette.isDark ? 22 : 20,
                            y: palette.isDark ? 18 : 16)
                    .mask { T3PopupShadowMask(radius: radius).fill(style: FillStyle(eoFill: true)) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

/// Everything within 120pt around a rounded card, without the card itself (for an even-odd fill).
struct T3PopupShadowMask: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        DiagnosticActivity.shared.count("T3PopupShadowMask.path")
        var path = Path(rect.insetBy(dx: -120, dy: -120))
        path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
        return path
    }
}

// MARK: Menu

/// A row of a `T3Menu`: an item, a separator or a group label.
struct T3MenuItem {
    enum Role { case item, separator, label }
    enum Mark: Equatable {
        case none
        /// `MenuRadioItem` / `SelectItem`: the chosen row is filled, with no check.
        case radio(Bool)
        /// `MenuCheckboxItem`: a check column before the title.
        case checkbox(Bool)
    }

    enum Icon {
        case lucide(LucideGlyph)
        case symbol(String)
        case view(AnyView)
    }

    var role = Role.item
    /// Localization key, or the text itself when `isVerbatim`.
    var title = ""
    var isVerbatim = false
    var subtitle: String?
    /// Outline badge after the title, such as "Default".
    var badge: String?
    /// Draws the row's content instead of the icon, title and trailing values. `title` still names the row
    /// for typing and accessibility.
    var custom: AnyView?
    var icon: Icon?
    /// `MenuItemDetail`: trailing value in the secondary colour.
    var detail: String?
    /// `MenuShortcut`: trailing key chord.
    var shortcut: String?
    var mark = Mark.none
    /// `MenuRadioItemIndicator`: a 14pt check at the end of the chosen radio row.
    var showsCheck = false
    var isDestructive = false
    var isDisabled = false
    /// The menu stays open after the row is chosen (`closeOnClick={false}`).
    var keepsOpen = false
    var identifier: String?
    /// Tooltip of the row, shown as given; a disabled row can say why it is disabled.
    var help: String?
    var action: () -> Void = {}

    static let separator = T3MenuItem(role: .separator)

    static func label(_ title: String) -> T3MenuItem { T3MenuItem(role: .label, title: title) }

    static func item(_ title: String, verbatim: Bool = false, subtitle: String? = nil, icon: Icon? = nil,
                     detail: String? = nil, shortcut: String? = nil, destructive: Bool = false,
                     disabled: Bool = false, identifier: String? = nil, action: @escaping () -> Void) -> T3MenuItem {
        T3MenuItem(title: title, isVerbatim: verbatim, subtitle: subtitle, icon: icon, detail: detail,
                   shortcut: shortcut, isDestructive: destructive, isDisabled: disabled, identifier: identifier,
                   action: action)
    }

    static func radio(_ title: String, verbatim: Bool = false, subtitle: String? = nil, badge: String? = nil,
                      icon: Icon? = nil, selected: Bool, check: Bool = false, disabled: Bool = false,
                      identifier: String? = nil, action: @escaping () -> Void) -> T3MenuItem {
        T3MenuItem(title: title, isVerbatim: verbatim, subtitle: subtitle, badge: badge, icon: icon,
                   mark: .radio(selected), showsCheck: check, isDisabled: disabled, identifier: identifier,
                   action: action)
    }

    /// A row that draws its own content, for example an icon and title over a description.
    static func custom<Content: View>(_ title: String, selected: Bool? = nil, disabled: Bool = false,
                                      identifier: String? = nil, action: @escaping () -> Void,
                                      @ViewBuilder content: () -> Content) -> T3MenuItem {
        T3MenuItem(title: title, isVerbatim: true, custom: AnyView(content()),
                   mark: selected.map { .radio($0) } ?? .none, isDisabled: disabled, identifier: identifier,
                   action: action)
    }

    static func checkbox(_ title: String, verbatim: Bool = false, icon: Icon? = nil, checked: Bool,
                         identifier: String? = nil, action: @escaping () -> Void) -> T3MenuItem {
        T3MenuItem(title: title, isVerbatim: verbatim, icon: icon, mark: .checkbox(checked), keepsOpen: true,
                   identifier: identifier, action: action)
    }

    var isChoosable: Bool { role == .item && !isDisabled }

    var displayTitle: String { isVerbatim ? title : NSLocalizedString(title, comment: "") }
}

/// T3 Code's menu popup (ui/menu.tsx) and select popup (ui/select.tsx): a glass card with 4pt padding and 28pt
/// rows of radius 4. The pointer and the arrow keys move the highlight; Return or Space chooses.
struct T3Menu: View {
    enum Style {
        /// `MenuPopup`: at least 160pt wide; the highlight covers a checked radio row.
        case menu
        /// `SelectPopup`: as wide as its content (the placement adds the trigger's width); the chosen row keeps its fill.
        case select
        /// `ComboboxPopup`: rows highlight at foreground 9% and the chosen row is filled at 6%.
        case combobox
    }

    /// p-1 around the rows, the rows' min-h-7 and their px-2.
    static let padding: CGFloat = 4
    static let rowHeight: CGFloat = 28
    static let rowInset: CGFloat = 8

    let allItems: [T3MenuItem]
    var style = Style.menu
    var minWidth: CGFloat?
    /// Fixed width, for popups T3 Code sizes itself (`w-72`, `w-80`).
    var width: CGFloat?
    /// Placeholder of a search field above the rows (`ComboboxSearchInput`); typing filters them by title.
    var searchPrompt: String?
    let dismiss: () -> Void
    @State private var highlighted: Int?
    @State private var typed = ""
    @State private var typedAt = Date.distantPast
    @State private var query = ""
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(items: [T3MenuItem], style: Style = .menu, minWidth: CGFloat? = nil, width: CGFloat? = nil,
         searchPrompt: String? = nil, highlighted: Int? = nil, dismiss: @escaping () -> Void) {
        allItems = items
        self.style = style
        self.minWidth = minWidth
        self.width = width
        self.searchPrompt = searchPrompt
        self.dismiss = dismiss
        _highlighted = State(initialValue: highlighted)
    }

    /// The rows shown: all of them, or the items whose title contains what was typed in the search field.
    private var items: [T3MenuItem] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard searchPrompt != nil, !needle.isEmpty else { return allItems }
        return allItems.filter { $0.role == .item && $0.displayTitle.localizedCaseInsensitiveContains(needle) }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3Menu.body")
        VStack(alignment: .leading, spacing: 0) {
            if let searchPrompt { searchField(searchPrompt) }
            if items.isEmpty, searchPrompt != nil {
                Text("No matches found.")
                    .t3Font(size: 14)
                    .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
                    .frame(maxWidth: .infinity)
                    .padding(8)
            } else {
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollViewReader { reader in
                        ScrollView { rows }
                            .onChange(of: highlighted) { _, index in
                                if let index { reader.scrollTo(index) }
                            }
                    }
                }
            }
        }
        .frame(width: width)
        .frame(minWidth: width == nil ? minWidth ?? (style == .menu ? 160 : nil) : nil, alignment: .leading)
        .t3PopupSurface()
        .onChange(of: query) { _, _ in highlighted = T3MenuNavigation.next(after: nil, in: items, by: 1) }
        .background {
            WindowKeyMonitor(handle: handleKey)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var rows: some View {
        let _ = DiagnosticActivity.shared.count("T3Menu.rows")
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                switch item.role {
                case .separator:
                    T3MenuSeparator()
                case .label:
                    T3MenuGroupLabel(title: item.title)
                case .item:
                    Button { choose(index) } label: {
                        T3MenuRow(item: item, highlighted: highlighted == index, style: style)
                    }
                    .buttonStyle(.plain)
                    .disabled(item.isDisabled)
                    .help(item.help ?? "")
                    .onHover { inside in
                        if inside { highlighted = item.isDisabled ? nil : index } else if highlighted == index { highlighted = nil }
                    }
                    .accessibilityAddTraits(item.isMarked ? .isSelected : [])
                    .accessibilityIdentifier(item.identifier ?? "")
                    .id(index)
                }
            }
        }
        .padding(4)
    }

    /// `ComboboxSearchInput`: a 16pt magnifier and a borderless 14pt field over a hairline.
    private func searchField(_ prompt: String) -> some View {
        let _ = DiagnosticActivity.shared.count("T3Menu.searchField")
        let palette = T3Palette(colorScheme, t3Themes)
        return HStack(spacing: 4) {
            LucideIcon(.search, size: 16).foregroundStyle(palette.mutedForeground.opacity(0.55))
            TextField(text: $query, prompt: Text(localized: prompt)) { Text(localized: prompt) }
                .textFieldStyle(.plain)
                .labelsHidden()
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .focused($searching)
        }
        .frame(height: 26)
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(searching ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .task { searching = true }
    }

    private func choose(_ index: Int) {
        let items = items
        guard items.indices.contains(index), items[index].isChoosable else { return }
        let item = items[index]
        if !item.keepsOpen { dismiss() }
        item.action()
    }

    private func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty else { return false }
        let items = items
        // With a search field, typing, Space, Home and End belong to the field.
        let typing = searchPrompt != nil
        if typing, [kVK_Home, kVK_End, kVK_Space].contains(Int(event.keyCode)) { return false }
        if (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
        switch Int(event.keyCode) {
        case kVK_DownArrow: highlighted = T3MenuNavigation.next(after: highlighted, in: items, by: 1)
        case kVK_UpArrow: highlighted = T3MenuNavigation.next(after: highlighted, in: items, by: -1)
        case kVK_Home, kVK_PageUp: highlighted = T3MenuNavigation.next(after: nil, in: items, by: 1)
        case kVK_End, kVK_PageDown: highlighted = T3MenuNavigation.next(after: nil, in: items, by: -1)
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space:
            if !event.isARepeat, let highlighted { choose(highlighted) }
        case kVK_Tab: dismiss()
        case kVK_Escape: return false
        default:
            if typing { return false }
            // Typing a row's first letters moves the highlight to it, as in Base UI's typeahead.
            guard let characters = event.charactersIgnoringModifiers, !characters.isEmpty else { return true }
            let now = Date()
            typed = now.timeIntervalSince(typedAt) < 0.5 ? typed + characters : characters
            typedAt = now
            if let match = T3MenuNavigation.match(typed, in: items, from: highlighted) { highlighted = match }
        }
        return true
    }
}

/// Which row the arrow keys and typing land on.
enum T3MenuNavigation {
    /// The next choosable row from `current` in direction `step`, wrapping around; from nil, the first or the last.
    static func next(after current: Int?, in items: [T3MenuItem], by step: Int) -> Int? {
        let count = items.count
        guard count > 0, items.contains(where: \.isChoosable) else { return nil }
        var index = current ?? (step > 0 ? -1 : count)
        for _ in 0..<count {
            index = (index + step + count) % count
            if items[index].isChoosable { return index }
        }
        return current
    }

    /// The first choosable row after `current` whose title starts with `text`, ignoring case; the search wraps.
    static func match(_ text: String, in items: [T3MenuItem], from current: Int?) -> Int? {
        let count = items.count
        guard count > 0, !text.isEmpty else { return nil }
        // One repeated letter steps through the rows that start with it.
        let stepping = text.count > 1 && Set(text.lowercased()).count == 1
        let prefix = stepping ? String(text.prefix(1)) : text
        let start = (current ?? -1) + (text.count == 1 || stepping ? 1 : 0)
        for offset in 0..<count {
            let index = ((start + offset) % count + count) % count
            let item = items[index]
            if item.isChoosable, item.displayTitle.lowercased().hasPrefix(prefix.lowercased()) { return index }
        }
        return nil
    }
}

private extension T3MenuItem {
    var isMarked: Bool {
        switch mark {
        case .none: false
        case .radio(let on), .checkbox(let on): on
        }
    }
}

private struct T3MenuRow: View {
    let item: T3MenuItem
    let highlighted: Bool
    let style: T3Menu.Style
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3MenuRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let ink = item.isDestructive ? palette.destructiveForeground : palette.foreground
        HStack(spacing: 8) {
            if let custom = item.custom {
                custom
            } else {
                standard(palette, ink: ink)
            }
        }
        .t3Font(size: 14)
        .foregroundStyle(ink)
        .padding(.leading, 8)
        .padding(.trailing, item.mark.isCheckbox ? 16 : 8)
        .padding(.vertical, 4)
        .frame(minHeight: 28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill(palette), in: RoundedRectangle(cornerRadius: 4))
        .contentShape(RoundedRectangle(cornerRadius: 4))
        .opacity(item.isDisabled ? 0.64 : 1)
    }

    @ViewBuilder
    private func standard(_ palette: T3Palette, ink: Color) -> some View {
        let _ = DiagnosticActivity.shared.count("T3MenuRow.standard")
            if case .checkbox(let checked) = item.mark {
                T3MenuCheck()
                    .opacity(checked ? 1 : 0)
                    .frame(width: 16, height: 16)
            }
            if let icon = item.icon {
                Group {
                    switch icon {
                    case .lucide(let glyph): LucideIcon(glyph, size: 16)
                    case .symbol(let name): Image(systemName: name).t3Font(size: 13)
                    case .view(let view): view
                    }
                }
                .foregroundStyle(item.isDestructive ? ink : palette.mutedForeground.opacity(0.8))
                .frame(width: 16, height: 16)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    title.lineLimit(1)
                    if let badge = item.badge { T3OutlineBadge(title: badge) }
                }
                if let subtitle = item.subtitle {
                    Text(verbatim: subtitle)
                        .t3Font(size: 12)
                        .foregroundStyle(palette.mutedForeground)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if item.detail != nil || item.shortcut != nil { Spacer(minLength: 8) }
            if let detail = item.detail {
                Text(verbatim: detail)
                    .monospacedDigit()
                    .foregroundStyle(palette.secondaryLabel)
                    .lineLimit(1)
                    .padding(.leading, 8)
            }
            if let shortcut = item.shortcut {
                Text(verbatim: shortcut)
                    .t3Font(size: 12, weight: .medium)
                    .tracking(1.2)
                    .foregroundStyle(palette.secondaryLabel)
                    .lineLimit(1)
            }
            if item.showsCheck {
                if item.detail == nil && item.shortcut == nil { Spacer(minLength: 8) }
                LucideIcon(.check, size: 14).opacity(item.mark == .radio(true) ? 1 : 0)
            }
    }

    private var title: Text { item.isVerbatim ? Text(verbatim: item.title) : Text(localized: item.title) }

    /// data-selected / data-checked draw foreground 8%, data-highlighted draws the accent. A select keeps the
    /// chosen row's fill under the highlight; a menu's radio row shows the highlight instead.
    private func fill(_ palette: T3Palette) -> Color {
        let chosen = item.mark == .radio(true)
        if style == .combobox {
            return highlighted ? palette.itemHighlight : chosen ? palette.itemSelected : .clear
        }
        if chosen && (style == .select || !highlighted) { return palette.foreground.opacity(0.08) }
        return highlighted ? palette.accentFill : .clear
    }
}

private extension T3MenuItem.Mark {
    var isCheckbox: Bool {
        if case .checkbox = self { return true }
        return false
    }
}

/// The check T3 Code draws in MenuCheckboxItem: M5.252 12.7 10.2 18.63 18.748 5.37 on 24×24, stroke 1.75.
private struct T3MenuCheck: View {
    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3MenuCheck.body")
        Path { path in
            path.move(to: CGPoint(x: 5.252, y: 12.7))
            path.addLine(to: CGPoint(x: 10.2, y: 18.63))
            path.addLine(to: CGPoint(x: 18.748, y: 5.37))
        }
        .applying(CGAffineTransform(scaleX: 16.0 / 24, y: 16.0 / 24))
        .stroke(style: StrokeStyle(lineWidth: 1.75 * 16 / 24, lineCap: .round, lineJoin: .round))
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

/// T3 Code's Badge (variant outline, size sm): h16, radius 4, 10pt medium on the input fill.
struct T3OutlineBadge: View {
    let title: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3OutlineBadge.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Text(localized: title)
            .t3Font(size: 10, weight: .medium)
            .foregroundStyle(palette.foreground)
            .lineLimit(1)
            .padding(.horizontal, 3)
            .frame(minWidth: 16, minHeight: 16)
            .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(palette.input) }
    }
}

/// `MenuSeparator`: mx-2 my-1 h-px in the border colour.
struct T3MenuSeparator: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3MenuSeparator.body")
        Rectangle()
            .fill(T3Palette(colorScheme, t3Themes).border)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .accessibilityHidden(true)
    }
}

/// `MenuGroupLabel` / `SelectGroupLabel`: px-2 py-1.5, 12pt medium, muted.
struct T3MenuGroupLabel: View {
    let title: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3MenuGroupLabel.body")
        Text(localized: title)
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: Menu button

/// A button that opens a `T3Menu` beside itself (T3 Code's `Menu` + `MenuTrigger` + `MenuPopup`).
///
/// `label` receives true while the menu is open, for triggers that keep their hover look (`data-popup-open`).
/// The button takes the surrounding button style, so set one (often `.plain`) on the outside.
struct T3MenuButton<Label: View>: View {
    var placement = T3PopupPlacement()
    var style = T3Menu.Style.menu
    var minWidth: CGFloat?
    var width: CGFloat?
    var searchPrompt: String?
    let items: () -> [T3MenuItem]
    @ViewBuilder let label: (Bool) -> Label
    @State private var open = false

    init(placement: T3PopupPlacement = T3PopupPlacement(), style: T3Menu.Style = .menu, minWidth: CGFloat? = nil,
         width: CGFloat? = nil, searchPrompt: String? = nil,
         items: @escaping () -> [T3MenuItem], @ViewBuilder label: @escaping (Bool) -> Label) {
        self.placement = placement
        self.style = style
        self.minWidth = minWidth
        self.width = width
        self.searchPrompt = searchPrompt
        self.items = items
        self.label = label
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3MenuButton.body")
        Button { open.toggle() } label: { label(open) }
            .t3Popup(isPresented: $open, placement: placement) {
                let items = items()
                T3Menu(items: items, style: style, minWidth: minWidth, width: width, searchPrompt: searchPrompt,
                       highlighted: items.firstIndex { $0.mark == .radio(true) && style != .menu },
                       dismiss: { open = false })
            }
    }
}
