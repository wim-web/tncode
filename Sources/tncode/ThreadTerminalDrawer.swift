import AppKit
import SwiftUI

struct ThreadTerminalLocation: Hashable {
    let thread: UUID
    let path: String
}

struct ThreadTerminalDrawerState: Identifiable {
    enum SplitDirection { case horizontal, vertical }

    struct Group: Identifiable {
        let id = UUID()
        let number: Int
        var panes: [Int]
        var direction: SplitDirection = .horizontal
    }

    let id: ThreadTerminalLocation
    let sessionID = UUID()
    var isOpen = true
    private(set) var groups: [Group]
    private(set) var activePane: Int
    private(set) var focusRequest = 0
    private var nextPane: Int

    init(id: ThreadTerminalLocation, firstPane: Int = 1) {
        self.id = id
        groups = [Group(number: firstPane, panes: [firstPane])]
        activePane = firstPane
        nextPane = firstPane + 1
    }

    var activeGroup: Group? { groups.first { $0.panes.contains(activePane) } }
    var canSplit: Bool { activeGroup.map { $0.panes.count < ThreadTerminal.maxPanesPerGroup } ?? false }
    var panes: [Int] { groups.flatMap(\.panes) }
    var nextNumber: Int { nextPane }

    mutating func select(_ pane: Int) {
        guard panes.contains(pane) else { return }
        activePane = pane
        focusRequest += 1
    }

    mutating func cycle(by offset: Int) -> Bool {
        let order = panes
        guard order.count > 1, let index = order.firstIndex(of: activePane) else { return false }
        select(order[(index + offset + order.count) % order.count])
        return true
    }

    mutating func newTab(allocating number: Int? = nil) {
        let pane = number ?? nextPane
        nextPane = pane + 1
        groups.append(Group(number: pane, panes: [pane]))
        select(pane)
    }

    mutating func split(_ direction: SplitDirection, allocating number: Int? = nil) {
        guard canSplit,
              let group = groups.firstIndex(where: { $0.panes.contains(activePane) }),
              let index = groups[group].panes.firstIndex(of: activePane) else { return }
        let pane = number ?? nextPane
        nextPane = pane + 1
        groups[group].panes.insert(pane, at: index + 1)
        groups[group].direction = direction
        select(pane)
    }

    mutating func close(_ pane: Int) {
        guard let group = groups.firstIndex(where: { $0.panes.contains(pane) }),
              let index = groups[group].panes.firstIndex(of: pane) else { return }
        let creationOrder = panes.sorted()
        groups[group].panes.remove(at: index)
        let siblings = groups[group].panes
        if siblings.isEmpty { groups.remove(at: group) }
        if pane == activePane,
           let next = siblings.isEmpty
            ? creationOrder.first(where: { $0 > pane }) ?? creationOrder.last(where: { $0 < pane })
            : siblings[min(index, siblings.count - 1)] {
            select(next)
        }
        if groups.isEmpty { isOpen = false }
    }
}

struct TerminalDrawerHeight {
    static let defaultHeight: CGFloat = 280
    /// The drawer's top border (`border-t border-border/80`).
    static let divider: CGFloat = 1
    static let defaultContent = defaultHeight - divider
    private static let minimumHeight: CGFloat = 180

    let maximum: CGFloat
    var minimum: CGFloat { min(Self.minimumHeight, maximum) }

    init(viewport: CGFloat, reserved: CGFloat) {
        let windowCap = max(Self.minimumHeight, floor(viewport * 0.75))
        maximum = min(windowCap, max(0, floor(viewport - reserved)))
    }

    func clamp(_ height: CGFloat) -> CGFloat {
        let height = height.isFinite ? height.rounded() : Self.defaultHeight
        return min(maximum, max(minimum, height))
    }
}

struct ThreadTerminalDrawer: View {
    @Binding var drawer: ThreadTerminalDrawerState
    let selected: Bool
    let limits: TerminalDrawerHeight
    let allocateNumber: (() -> Int)?
    let requestClose: (Int) -> Void
    let removeDrawer: () -> Void
    @AppStorage private var preferredHeight: Double?
    @State private var dragHeight: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(drawer: Binding<ThreadTerminalDrawerState>, selected: Bool, limits: TerminalDrawerHeight,
         allocateNumber: (() -> Int)? = nil, requestClose: @escaping (Int) -> Void,
         removeDrawer: @escaping () -> Void) {
        _drawer = drawer
        self.selected = selected
        self.limits = limits
        self.allocateNumber = allocateNumber
        self.requestClose = requestClose
        self.removeDrawer = removeDrawer
        _preferredHeight = AppStorage("terminal-drawer-height.\(drawer.wrappedValue.id.thread.uuidString)")
    }

    private var visible: Bool { selected && drawer.isOpen }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadTerminalDrawer.body")
        let height = limits.clamp(dragHeight ?? preferredHeight.map { CGFloat($0) } ?? TerminalDrawerHeight.defaultHeight)
        let palette = T3Palette(colorScheme, t3Themes)
        // T3 has no toolbar row: the controls float over the terminal or head the terminal list.
        VStack(spacing: 0) {
            Rectangle()
                .fill(palette.border.opacity(0.8))
                .frame(height: TerminalDrawerHeight.divider)
                .accessibilityHidden(true)
            TerminalGroupChrome(groups: drawer.groups.map {
                                    .init(id: $0.id, number: $0.number, panes: $0.panes, direction: $0.direction)
                                },
                                activePane: drawer.activePane, canSplit: drawer.canSplit, controlsShown: visible,
                                identifiers: .drawer, perform: handle, select: { drawer.select($0) }) {
                ZStack {
                    ForEach(drawer.groups) { group in
                        let presented = visible && drawer.activeGroup?.id == group.id
                        let layout = group.direction == .horizontal
                            ? AnyLayout(HStackLayout(spacing: 0))
                            : AnyLayout(VStackLayout(spacing: 0))
                        layout {
                            ForEach(Array(group.panes.enumerated()), id: \.element) { index, pane in
                                paneView(pane, presented: presented)
                                    .modifier(TerminalPaneSeparator(index: index, direction: group.direction,
                                                                    active: drawer.activePane == pane))
                            }
                        }
                        .opacity(presented ? 1 : 0)
                        .accessibilityHidden(!presented)
                        .allowsHitTesting(presented)
                    }
                }
            }
            .frame(height: max(0, height - TerminalDrawerHeight.divider))
        }
        .frame(height: visible ? height : 0, alignment: .top)
        .clipped()
        .overlay(alignment: .top) {
            if visible && height > 0 {
                TerminalDrawerDivider(height: height, limits: limits, onDrag: { dragHeight = $0 }) {
                    preferredHeight = Double($0)
                }
                .frame(height: min(6, height))
            }
        }
        .onChange(of: visible) { _, visible in
            if !visible { dragHeight = nil }
        }
        .onChange(of: limits.maximum) { _, maximum in
            if let dragHeight {
                self.dragHeight = maximum > 0 ? limits.clamp(dragHeight) : nil
            }
        }
        .onChange(of: drawer.groups.isEmpty) { _, empty in
            if empty {
                preferredHeight = nil
                removeDrawer()
            }
        }
    }

    private func handle(_ command: ThreadTerminal.Command, in pane: Int) {
        switch command {
        case .new: drawer.newTab(allocating: allocateNumber?())
        case .split: drawer.split(.horizontal, allocating: allocateNumber?())
        case .splitVertical: drawer.split(.vertical, allocating: allocateNumber?())
        case .close: requestClose(pane)
        }
    }

    private func paneView(_ pane: Int, presented: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadTerminalDrawer.paneView")
        let active = drawer.activePane == pane
        return ThreadTerminal(location: drawer.id, number: pane, visible: presented,
                              focusRequest: presented && active ? drawer.focusRequest : nil,
                              onFocus: { if drawer.activePane != pane { drawer.select(pane) } },
                              onCycle: { drawer.cycle(by: $0) },
                              onCommand: { handle($0, in: pane) }, onHide: { drawer.isOpen = false })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Split panes sit edge to edge; each pane after the first draws a 1pt line on its leading (side by side) or top
/// (stacked) edge, in the border color for the selected pane and at 70% for the others (TerminalSplitPanes).
/// The modifier keeps the same structure for every pane so closing a sibling never rebuilds a terminal view.
struct TerminalPaneSeparator: ViewModifier {
    let index: Int
    let direction: ThreadTerminalDrawerState.SplitDirection
    let active: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("TerminalPaneSeparator.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let line: CGFloat = index > 0 ? 1 : 0
        let sideBySide = direction == .horizontal
        content
            .padding(.leading, sideBySide ? line : 0)
            .padding(.top, sideBySide ? 0 : line)
            .background(alignment: sideBySide ? .leading : .top) {
                Rectangle()
                    .fill(active ? palette.border : palette.border.opacity(0.7))
                    .frame(width: sideBySide ? line : nil, height: sideBySide ? nil : line)
                    .accessibilityHidden(true)
            }
    }
}

/// A terminal group as `TerminalGroupChrome` lists it.
struct TerminalChromeGroup: Identifiable {
    let id: AnyHashable
    /// The group's number, used in its header's identifier.
    let number: Int
    let panes: [Int]
    let direction: ThreadTerminalDrawerState.SplitDirection
}

/// Accessibility identifiers for `TerminalGroupChrome`, kept apart for the drawer and the right panel since both can
/// be on screen.
struct TerminalChromeIdentifiers {
    let split: String
    let splitVertical: String
    let new: String
    let close: String
    let group: (Int) -> String
    let row: (Int) -> String
    let closeRow: (Int) -> String

    static let drawer = TerminalChromeIdentifiers(
        split: "split-terminal-horizontal", splitVertical: "split-terminal-vertical",
        new: "new-terminal", close: "close-terminal",
        group: { "terminal-tab-\($0)" }, row: { "terminal-row-\($0)" }, closeRow: { "close-terminal-pane-\($0)" })
    static let rightPanel = TerminalChromeIdentifiers(
        split: "split-right-terminal-horizontal", splitVertical: "split-right-terminal-vertical",
        new: "new-right-terminal", close: "close-right-terminal-pane",
        group: { "right-terminal-group-\($0)" }, row: { "right-terminal-row-\($0)" },
        closeRow: { "close-right-panel-pane-\($0)" })
}

/// The controls T3's ThreadTerminalDrawer draws around a terminal group, shared by the drawer and right panel
/// terminal tabs. With one terminal, Split, Split vertically, New and Close float in a bordered group 8pt from the
/// top right. With two or more, a 144pt list on the right holds the same buttons in a 22pt strip above the terminals,
/// grouped as Single, Side by side or Stacked.
struct TerminalGroupChrome<Panes: View>: View {
    let groups: [TerminalChromeGroup]
    let activePane: Int
    let canSplit: Bool
    /// False while the terminals are out of sight: the layout stays put so the terminals keep their size,
    /// but the controls leave accessibility and hit testing.
    let controlsShown: Bool
    let identifiers: TerminalChromeIdentifiers
    /// Runs a command for a pane: the buttons act on the active pane, a row's × on its own pane.
    let perform: (ThreadTerminal.Command, Int) -> Void
    let select: (Int) -> Void
    @ViewBuilder let panes: () -> Panes
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings

    static var listWidth: CGFloat { 144 }

    private var terminalCount: Int { groups.reduce(0) { $0 + $1.panes.count } }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TerminalGroupChrome.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let showsList = terminalCount > 1
        HStack(spacing: showsList ? 6 : 0) {
            panes()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsList {
                list(palette)
                    .frame(width: Self.listWidth)
                    .accessibilityHidden(!controlsShown)
                    .allowsHitTesting(controlsShown)
            }
        }
        .background(palette.canvas)
        .overlay(alignment: .topTrailing) {
            if !showsList && controlsShown {
                floatingActions(palette)
                    .padding(.top, 8)
                    .padding(.trailing, 8)
            }
        }
    }

    private func label(_ command: ThreadTerminal.Command) -> String {
        let max = ThreadTerminal.maxPanesPerGroup
        let shortcut = command.shortcut(in: keybindings)
        switch command {
        case .split:
            guard canSplit else { return String(localized: "Split Terminal Horizontally (max \(max) per group)") }
            return shortcut.map { String(localized: "Split Terminal Horizontally (\($0))") }
                ?? String(localized: "Split Terminal Horizontally")
        case .splitVertical:
            guard canSplit else { return String(localized: "Split Terminal Vertically (max \(max) per group)") }
            return shortcut.map { String(localized: "Split Terminal Vertically (\($0))") }
                ?? String(localized: "Split Terminal Vertically")
        case .new:
            return shortcut.map { String(localized: "New Terminal (\($0))") } ?? String(localized: "New Terminal")
        case .close:
            return String(localized: "Close Terminal")
        }
    }

    private func identifier(_ command: ThreadTerminal.Command) -> String {
        switch command {
        case .split: identifiers.split
        case .splitVertical: identifiers.splitVertical
        case .new: identifiers.new
        case .close: identifiers.close
        }
    }

    private func glyph(_ command: ThreadTerminal.Command) -> LucideGlyph {
        switch command {
        case .split: .squareSplitHorizontal
        case .splitVertical: .squareSplitVertical
        case .new: .plus
        case .close: .trash2
        }
    }

    private static var commands: [ThreadTerminal.Command] { [.split, .splitVertical, .new, .close] }

    private func actionButton(_ command: ThreadTerminal.Command, strip: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("TerminalGroupChrome.actionButton")
        let label = label(command)
        return Button { perform(command, activePane) } label: {
            LucideIcon(glyph(command), size: 13)
        }
        .buttonStyle(TerminalActionButtonStyle(strip: strip))
        .disabled((command == .split || command == .splitVertical) && !canSplit)
        .help(Text(verbatim: label))
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityIdentifier(identifier(command))
    }

    /// One terminal: a bordered group 8pt from the top right, with 1×16 separators.
    private func floatingActions(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("TerminalGroupChrome.floatingActions")
        return HStack(spacing: 0) {
            ForEach(Array(Self.commands.enumerated()), id: \.offset) { index, command in
                if index > 0 {
                    Rectangle()
                        .fill(palette.border.opacity(0.8))
                        .frame(width: 1, height: 16)
                        .accessibilityHidden(true)
                }
                actionButton(command, strip: false)
            }
        }
        .background(palette.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border.opacity(0.8)).allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
    }

    /// Two or more terminals: the buttons in a 22pt strip, then every terminal by group.
    private func list(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("TerminalGroupChrome.list")
        let border = palette.border.opacity(0.7)
        let showsHeaders = groups.count > 1 || groups.contains { $0.panes.count > 1 }
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                ForEach(Array(Self.commands.enumerated()), id: \.offset) { index, command in
                    if index > 0 {
                        Rectangle().fill(border).frame(width: 1).accessibilityHidden(true)
                    }
                    actionButton(command, strip: true)
                }
            }
            .frame(height: 21)
            Rectangle().fill(border).frame(height: 1).accessibilityHidden(true)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            if showsHeaders {
                                TerminalGroupHeader(group: group, active: group.panes.contains(activePane),
                                                    identifier: identifiers.group(group.number)) {
                                    select(group.panes.contains(activePane) ? activePane : group.panes.first ?? activePane)
                                }
                            }
                            VStack(spacing: 2) {
                                ForEach(group.panes, id: \.self) { pane in
                                    TerminalListRow(pane: pane, active: pane == activePane,
                                                    selectIdentifier: identifiers.row(pane),
                                                    closeIdentifier: identifiers.closeRow(pane),
                                                    select: { select(pane) },
                                                    close: { perform(.close, pane) })
                                }
                            }
                        }
                        .padding(.bottom, 2)
                    }
                }
                .padding(4)
            }
        }
        .padding(1)
        .background(palette.muted.opacity(0.1))
        .overlay { Rectangle().strokeBorder(border).allowsHitTesting(false) }
    }

    /// Group heading: h22, radius 4, 11pt, its layout's icon and name and a 10pt terminal count.
    private struct TerminalGroupHeader: View {
        let group: TerminalChromeGroup
        let active: Bool
        let identifier: String
        let action: () -> Void
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.t3Themes) private var t3Themes
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("TerminalGroupHeader.body")
            let palette = T3Palette(colorScheme, t3Themes)
            let split = group.panes.count > 1
            let title = !split ? String(localized: "Single")
                : group.direction == .vertical ? String(localized: "Stacked") : String(localized: "Side by side")
            let glyph: LucideGlyph = !split ? .square
                : group.direction == .vertical ? .squareSplitVertical : .squareSplitHorizontal
            Button(action: action) {
                HStack(spacing: 4) {
                    LucideIcon(glyph, size: 12)
                    Text(verbatim: title)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: "\(group.panes.count)")
                        .t3Font(size: 10)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground.opacity(0.7))
                }
                .t3Font(size: 11)
                .foregroundStyle(active || hovering ? palette.foreground : palette.mutedForeground)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(active ? palette.accentFill.opacity(0.5) : hovering ? palette.accentFill.opacity(0.4) : .clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel(Text(verbatim: "\(title), \(group.panes.count)"))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier(identifier)
        }
    }
}

/// Terminal list row: h24, radius 6, 12pt, 6/8 side insets, accent when selected. Its 12pt terminal icon turns into ×
/// while the row is hovered.
private struct TerminalListRow: View {
    let pane: Int
    let active: Bool
    let selectIdentifier: String
    let closeIdentifier: String
    let select: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false
    @State private var hoveringClose = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TerminalListRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let title = String(localized: "Terminal \(pane)")
        let closeLabel = String(localized: "Close \(title)")
        HStack(spacing: 2) {
            Button(action: close) {
                LucideIcon(hovering ? .x : .squareTerminal, size: 12)
                    .frame(width: 16, height: 16)
                    .background(hoveringClose ? palette.muted : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringClose = $0 }
            .help(Text(verbatim: closeLabel))
            .accessibilityLabel(Text(verbatim: closeLabel))
            .accessibilityIdentifier(closeIdentifier)
            Button(action: select) {
                Text(verbatim: title)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier(selectIdentifier)
        }
        .t3Font(size: 12)
        .foregroundStyle(active || hovering ? palette.foreground : palette.mutedForeground)
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 24)
        .background(active ? palette.accentFill : hovering ? palette.accentFill.opacity(0.6) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onHover { hovering = $0 }
    }
}

/// Terminal action button: a 13pt icon at 90% foreground with 4pt padding, accent on hover (accent at 70% in the
/// list's strip, where it fills the strip's height), 64% opacity when unavailable.
private struct TerminalActionButtonStyle: ButtonStyle {
    let strip: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("TerminalActionButtonStyle.makeBody")
        Chrome(configuration: configuration, strip: strip, palette: T3Palette(colorScheme, t3Themes),
               isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let strip: Bool
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            let fill = strip ? palette.accentFill.opacity(0.7) : palette.accentFill
            configuration.label
                .foregroundStyle(palette.foreground.opacity(0.9))
                .padding(.horizontal, 4)
                .padding(.vertical, strip ? 0 : 4)
                .frame(maxHeight: strip ? .infinity : nil)
                .background(isEnabled && (hovering || configuration.isPressed) ? fill : .clear)
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

private struct TerminalDrawerDivider: NSViewRepresentable {
    let height: CGFloat
    let limits: TerminalDrawerHeight
    let onDrag: (CGFloat?) -> Void
    let onResize: (CGFloat) -> Void

    func makeNSView(context: Context) -> TerminalDrawerDividerView {
        DiagnosticActivity.shared.count("TerminalDrawerDivider.makeNSView")
        return TerminalDrawerDividerView()
    }

    func updateNSView(_ view: TerminalDrawerDividerView, context: Context) {
        DiagnosticActivity.shared.count("TerminalDrawerDivider.updateNSView")
        view.update(height: height, limits: limits, onDrag: onDrag, onResize: onResize)
    }
}

final class TerminalDrawerDividerView: NSView {
    private struct Drag {
        let startY: CGFloat
        let startHeight: CGFloat

        func height(at event: NSEvent, within limits: TerminalDrawerHeight) -> CGFloat {
            limits.clamp(startHeight + event.locationInWindow.y - startY)
        }
    }

    private var height: CGFloat = TerminalDrawerHeight.defaultHeight
    private var limits = TerminalDrawerHeight(viewport: 0, reserved: 0)
    private var onDrag: ((CGFloat?) -> Void)?
    private var onResize: ((CGFloat) -> Void)?
    private var drag: Drag?

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityOrientation(.horizontal)
        setAccessibilityLabel(String(localized: "Resize Terminal Drawer"))
        setAccessibilityIdentifier("terminal-drawer-resize-handle")
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    func update(height: CGFloat, limits: TerminalDrawerHeight, onDrag: @escaping (CGFloat?) -> Void,
                onResize: @escaping (CGFloat) -> Void) {
        let changed = self.height != height
        self.height = height
        self.limits = limits
        self.onDrag = onDrag
        self.onResize = onResize
        setAccessibilityMinValue(NSNumber(value: Double(limits.minimum)))
        setAccessibilityMaxValue(NSNumber(value: Double(limits.maximum)))
        if changed { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    override func resetCursorRects() {
        if #available(macOS 15, *) {
            addCursorRect(bounds, cursor: .rowResize(directions: .all))
        } else {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }
    }

    override func mouseDown(with event: NSEvent) {
        drag = Drag(startY: event.locationInWindow.y, startHeight: height)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        onDrag?(drag.height(at: event, within: limits))
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        onDrag?(nil)
        let end = drag.height(at: event, within: limits)
        if end > 0, end != limits.clamp(drag.startHeight) { onResize?(end) }
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: Double(height))
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let value = value as? NSNumber, value.doubleValue.isFinite else { return }
        adjustHeight(to: CGFloat(value.doubleValue))
    }

    override func accessibilityPerformIncrement() -> Bool {
        adjustHeight(to: height + 16)
    }

    override func accessibilityPerformDecrement() -> Bool {
        adjustHeight(to: height - 16)
    }

    @discardableResult
    private func adjustHeight(to proposed: CGFloat) -> Bool {
        let end = limits.clamp(proposed)
        guard drag == nil, end != height, end > 0, let onResize else { return false }
        onResize(end)
        return true
    }
}
