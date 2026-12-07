import SwiftUI

private struct OpenWorkspaceContentLinkKey: EnvironmentKey {
    static let defaultValue: (@MainActor (URL) -> Void)? = nil
}

extension EnvironmentValues {
    @MainActor var openWorkspaceContentLink: @MainActor (URL) -> Void {
        get { self[OpenWorkspaceContentLinkKey.self] ?? openURL.callAsFunction }
        set { self[OpenWorkspaceContentLinkKey.self] = newValue }
    }
}

enum WorkspacePanelTab: Hashable, Identifiable {
    case browser, files, changes, linkedItems, pullRequest(GitHubPullRequestReference), terminal(Int), sideChat(UUID)
    /// Another thread's conversation beside this one: a subagent's, opened from Lineage or the transcript.
    case thread(UUID)

    var id: String {
        switch self {
        case .browser: "browser"
        case .files: "files"
        case .changes: "changes"
        case .linkedItems: "linked-items"
        case .pullRequest(let reference): "pr-\(reference.repository.slug)-\(reference.number)"
        case .terminal(let number): "terminal-\(number)"
        case .sideChat(let id): "side-chat-\(id)"
        case .thread(let id): "thread-\(id)"
        }
    }

    var title: String {
        switch self {
        case .browser: String(localized: "Browser")
        case .files: String(localized: "Files")
        case .changes: String(localized: "Diff")
        case .linkedItems: String(localized: "Linked items")
        case .pullRequest(let reference): "#\(reference.number) · \(reference.repository.slug)"
        case .terminal(let number): String(localized: "Terminal \(number)")
        case .sideChat: String(localized: "Side chat")
        case .thread: String(localized: "Thread")
        }
    }

    /// The Lucide icon T3 draws for the surface (RightPanelTabs.tsx SurfaceIcon and the surface menus).
    var glyph: LucideGlyph {
        switch self {
        case .browser: .earth
        case .files: .files
        case .changes: .fileDiff
        case .linkedItems: .link2
        case .pullRequest: .gitPullRequestArrow
        case .terminal: .squareTerminal
        case .sideChat: .messagesSquare
        case .thread: .bot
        }
    }

    /// SF Symbol stand-in for `glyph`, for menus that still take a symbol name.
    var icon: String {
        switch self {
        case .browser: "globe"
        case .files: "folder"
        case .changes: "doc.text"
        case .linkedItems: "link"
        case .pullRequest: "arrow.triangle.branch"
        case .terminal: "terminal"
        case .sideChat: "bubble.left.and.bubble.right"
        case .thread: "person.crop.circle"
        }
    }
}

struct WorkspaceRightPanelState {
    struct TerminalGroup {
        var panes: [Int]
        var selectedPane: Int
        var direction: ThreadTerminalDrawerState.SplitDirection = .horizontal

        var canSplit: Bool { panes.count < ThreadTerminal.maxPanesPerGroup }
    }

    var isOpen = false {
        didSet { if isOpen != oldValue { interactionRevision += 1 } }
    }
    private(set) var interactionRevision = 0
    private(set) var tabs: [WorkspacePanelTab] = []
    private(set) var selected: WorkspacePanelTab?
    private(set) var terminals: [WorkspacePanelTab: TerminalGroup] = [:]
    private(set) var location: ThreadTerminalLocation?
    private(set) var nextNumber = 1
    private(set) var focusRequest = 0

    var visibleTab: WorkspacePanelTab? { isOpen ? selected : nil }
    var visibleTerminal: TerminalGroup? { visibleTab.flatMap { terminals[$0] } }

    mutating func show(_ tab: WorkspacePanelTab) {
        interactionRevision += 1
        if !tabs.contains(tab) { tabs.append(tab) }
        isOpen = true
        selected = tab
        if terminals[tab] != nil { focusRequest += 1 }
    }

    mutating func showProactive(_ tab: WorkspacePanelTab) {
        let revision = interactionRevision
        show(tab)
        interactionRevision = revision
    }

    mutating func addTerminal(_ number: Int, at location: ThreadTerminalLocation) {
        if self.location != location { close(Array(terminals.keys)) }
        self.location = location
        nextNumber = number + 1
        let tab = WorkspacePanelTab.terminal(number)
        terminals[tab] = TerminalGroup(panes: [number], selectedPane: number)
        show(tab)
    }

    mutating func selectPane(_ pane: Int, in tab: WorkspacePanelTab) {
        guard terminals[tab]?.panes.contains(pane) == true else { return }
        terminals[tab]?.selectedPane = pane
        show(tab)
    }

    mutating func split(_ direction: ThreadTerminalDrawerState.SplitDirection, allocating pane: Int) {
        guard let tab = visibleTab, var group = terminals[tab], group.canSplit else { return }
        nextNumber = pane + 1
        group.panes.append(pane)
        group.direction = direction
        terminals[tab] = group
        selectPane(pane, in: tab)
    }

    mutating func cycle(by offset: Int) -> Bool {
        guard let tab = visibleTab, let active = terminals[tab]?.selectedPane else { return false }
        let order = tabs.flatMap { terminals[$0]?.panes ?? [] }
        guard order.count > 1, let index = order.firstIndex(of: active) else { return false }
        let pane = order[(index + offset + order.count) % order.count]
        guard let target = tabs.first(where: { terminals[$0]?.panes.contains(pane) == true }) else { return false }
        selectPane(pane, in: target)
        return true
    }

    mutating func closePane(_ pane: Int, in tab: WorkspacePanelTab) {
        guard var group = terminals[tab], group.panes.contains(pane) else { return }
        group.panes.removeAll { $0 == pane }
        guard let last = group.panes.last else { close([tab]); return }
        if group.selectedPane == pane {
            group.selectedPane = last
            if visibleTab == tab { focusRequest += 1 }
        }
        terminals[tab] = group
    }

    mutating func close(_ targets: [WorkspacePanelTab]) {
        if tabs.contains(where: targets.contains) { interactionRevision += 1 }
        let index = selected.flatMap { tabs.firstIndex(of: $0) }
        tabs.removeAll { targets.contains($0) }
        for tab in targets { terminals.removeValue(forKey: tab) }
        if terminals.isEmpty { location = nil }
        if let selected, targets.contains(selected) {
            self.selected = index.flatMap { tabs.isEmpty ? nil : tabs[min($0, tabs.count - 1)] }
            if let visibleTab, terminals[visibleTab] != nil { focusRequest += 1 }
        }
        if tabs.isEmpty { isOpen = false }
    }

    mutating func move(_ tab: WorkspacePanelTab, to target: WorkspacePanelTab) {
        guard let from = tabs.firstIndex(of: tab), let to = tabs.firstIndex(of: target), from != to else { return }
        tabs.remove(at: from)
        tabs.insert(tab, at: to)
    }
}

struct ThreadPullRequestPanelInput: Equatable {
    let scope: ThreadGitHubScope
    let references: [GitHubPullRequestReference]
    let enabled: Bool
    let running: Bool
}

struct ThreadPullRequestPanelObservation {
    private struct Entry {
        let references: [GitHubPullRequestReference]
        let running: Bool
        let panelRevision: Int
    }

    private var entries: [ThreadGitHubScope: Entry] = [:]

    mutating func observe(_ input: ThreadPullRequestPanelInput, panel: WorkspaceRightPanelState) -> WorkspacePanelTab? {
        let previous = entries[input.scope]
        let revision = (input.running && previous?.running != true) || previous == nil
            ? panel.interactionRevision : previous?.panelRevision ?? panel.interactionRevision
        entries[input.scope] = Entry(references: input.references, running: input.running, panelRevision: revision)
        guard let first = input.references.first, input.references != previous?.references,
              revision == panel.interactionRevision else { return nil }
        if let old = previous?.references.first, first != old, !input.references.contains(old),
           panel.visibleTab == .pullRequest(old) {
            return .pullRequest(first)
        }
        guard input.enabled else { return nil }
        let tab: WorkspacePanelTab = input.references.count == 1 ? .pullRequest(first) : .linkedItems
        return panel.tabs.contains(tab) ? nil : tab
    }
}

struct RightPanelBounds: PreferenceKey {
    struct Bounds {
        var panel: Anchor<CGRect>?
        var terminal: Anchor<CGRect>?
        /// The tab strip's "+" slot, for anchoring the add-surface menu below it (T3: align start, side bottom, offset 6).
        var addSurface: Anchor<CGRect>?
    }

    static let defaultValue = Bounds()
    static func reduce(value: inout Bounds, nextValue: () -> Bounds) {
        DiagnosticActivity.shared.count("RightPanelBounds.reduce")
        let next = nextValue()
        value.panel = next.panel ?? value.panel
        value.terminal = next.terminal ?? value.terminal
        value.addSurface = next.addSurface ?? value.addSurface
    }
}

/// A right panel terminal tab, drawn with the same chrome as the terminal drawer (T3 renders the drawer in panel mode,
/// PersistentThreadTerminals.tsx): the action buttons float at the top right, or sit above the terminal list once the
/// tab holds two or more terminals.
struct WorkspaceTerminalGroupView: View {
    let group: WorkspaceRightPanelState.TerminalGroup
    let location: ThreadTerminalLocation
    let bounds: CGRect?
    let focusRequest: Int
    let select: (Int) -> Void
    let cycle: (Int) -> Bool
    let command: (ThreadTerminal.Command, Int) -> Void
    let hide: () -> Void
    @State private var lastBounds = CGRect(x: 0, y: 0, width: 360, height: TerminalDrawerHeight.defaultContent)

    var body: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceTerminalGroupView.body")
        let frame = bounds ?? lastBounds
        let visible = bounds != nil
        let layout = group.direction == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        TerminalGroupChrome(groups: [.init(id: "right-panel", number: group.panes.first ?? 0, panes: group.panes,
                                           direction: group.direction)],
                            activePane: group.selectedPane, canSplit: group.canSplit, controlsShown: visible,
                            identifiers: .rightPanel, perform: command, select: select) {
            layout {
                ForEach(Array(group.panes.enumerated()), id: \.element) { index, pane in
                    let active = pane == group.selectedPane
                    ThreadTerminal(location: location, number: pane, visible: visible,
                                   focusRequest: visible && active ? focusRequest : nil,
                                   onFocus: { if !active { select(pane) } }, onCycle: cycle,
                                   identifier: "right-terminal-pane-\(pane)", onCommand: { command($0, pane) },
                                   onHide: hide)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .modifier(TerminalPaneSeparator(index: index, direction: group.direction, active: active))
                }
            }
        }
        .frame(width: frame.width, height: frame.height)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
        .allowsHitTesting(visible)
        .position(x: frame.midX, y: frame.midY)
        .onChange(of: bounds, initial: true) { _, bounds in
            if let bounds { lastBounds = bounds }
        }
    }
}

/// The state a thread tab's icon marks with a 6pt dot at its top right (RightPanelTabs.tsx ThreadSurfaceIcon): a
/// muted dot while the thread works, an info dot while it waits on the user.
enum PanelTabStatus: Equatable {
    case running, needsApproval, needsInput

    init?(_ status: WorkspaceModel.BackgroundTurnStatus?) {
        switch status {
        case .working?: self = .running
        case .pendingApproval?: self = .needsApproval
        case .awaitingInput?: self = .needsInput
        case nil: return nil
        }
    }

    func color(_ palette: T3Palette) -> Color {
        self == .running ? palette.mutedForeground : palette.info
    }
}

enum WorkspacePanelTabMetrics {
    /// `--workspace-topbar-height`.
    static let barHeight: CGFloat = 52
}

/// The right panel's tab bar (RightPanelTabs.tsx): h52, 8pt leading inset, tabs 4pt apart with the "+" slot right
/// after the last tab inside the scrolling strip, faded edges and scroll chevrons once the tabs overflow, then the
/// caller's trailing slot flush against the trailing edge (pass `Color.clear.frame(width: 112)` to reserve T3's
/// `pr-28` for window controls overlaid there).
struct WorkspacePanelTabs<AddButton: View, Trailing: View>: View {
    let panel: WorkspaceRightPanelState
    let select: (WorkspacePanelTab) -> Void
    let close: ([WorkspacePanelTab]) -> Void
    let move: (WorkspacePanelTab, WorkspacePanelTab) -> Void
    let titleForTab: (WorkspacePanelTab) -> String
    let statusForTab: (WorkspacePanelTab) -> PanelTabStatus?
    /// Opens a thread tab's conversation in the main view (the tab menu's Open in main view).
    let openInMainView: ((WorkspacePanelTab) -> Void)?
    let addButton: () -> AddButton
    let trailing: () -> Trailing
    @State private var tabFrames: [WorkspacePanelTab: CGRect] = [:]
    @State private var metrics = TabScrollMetrics()
    @Namespace private var tabStrip
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(panel: WorkspaceRightPanelState,
         select: @escaping (WorkspacePanelTab) -> Void,
         close: @escaping ([WorkspacePanelTab]) -> Void,
         move: @escaping (WorkspacePanelTab, WorkspacePanelTab) -> Void,
         titleForTab: @escaping (WorkspacePanelTab) -> String = { $0.title },
         statusForTab: @escaping (WorkspacePanelTab) -> PanelTabStatus? = { _ in nil },
         openInMainView: ((WorkspacePanelTab) -> Void)? = nil,
         @ViewBuilder addButton: @escaping () -> AddButton,
         @ViewBuilder trailing: @escaping () -> Trailing) {
        self.panel = panel
        self.select = select
        self.close = close
        self.move = move
        self.titleForTab = titleForTab
        self.statusForTab = statusForTab
        self.openInMainView = openInMainView
        self.addButton = addButton
        self.trailing = trailing
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("WorkspacePanelTabs.body")
        HStack(spacing: 0) {
            ScrollViewReader { scroll in
                HStack(spacing: 4) {
                    strip
                    if metrics.hasOverflow { scrollButtons(scroll) }
                }
                .onChange(of: panel.selected, initial: true) { _, selected in
                    if let selected { scroll.scrollTo(selected) }
                }
                .onChange(of: metrics.hasOverflow) { _, overflowing in
                    if overflowing, let selected = panel.selected { scroll.scrollTo(selected) }
                }
            }
            .padding(.leading, 8)
            trailing()
        }
        .frame(maxWidth: .infinity)
        .frame(height: WorkspacePanelTabMetrics.barHeight)
        .background(WindowDragArea())
        .onPreferenceChange(TabFrames.self) { tabFrames = $0 }
    }

    private var strip: some View {
        let _ = DiagnosticActivity.shared.count("WorkspacePanelTabs.strip")
        return ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(panel.tabs) { tab in
                    tabButton(tab).id(tab)
                }
                addButton()
                    .anchorPreference(key: RightPanelBounds.self, value: .bounds) { .init(addSurface: $0) }
                    .id(AddSlot.id)
            }
            .frame(maxHeight: .infinity)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: TabContentFrame.self, value: geometry.frame(in: .named(tabStrip)))
                }
            }
        }
        .scrollIndicators(.hidden)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: TabViewportWidth.self, value: geometry.size.width)
            }
            MiddleClickArea { point in
                guard let tab = panel.tabs.first(where: { tabFrames[$0]?.contains(point) == true }) else {
                    return false
                }
                close([tab])
                return true
            }
            .accessibilityHidden(true)
        }
        .coordinateSpace(name: tabStrip)
        .mask { fadeMask }
        .onPreferenceChange(TabContentFrame.self) { metrics.content = $0 }
        .onPreferenceChange(TabViewportWidth.self) { metrics.viewport = $0 }
    }

    /// `scrollFade`: each edge fades over up to 24pt while tabs are scrolled past it.
    private var fadeMask: some View {
        let _ = DiagnosticActivity.shared.count("WorkspacePanelTabs.fadeMask")
        return HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: min(24, metrics.hiddenLeading))
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: min(24, metrics.hiddenTrailing))
        }
    }

    private func scrollButtons(_ scroll: ScrollViewProxy) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspacePanelTabs.scrollButtons")
        let palette = T3Palette(colorScheme, t3Themes)
        return HStack(spacing: 2) {
            scrollButton("Scroll tabs left", glyph: .chevronLeft, id: "scroll-right-panel-tabs-left") {
                scrollTabs(by: -1, scroll)
            }
            .disabled(!metrics.canScrollLeft)
            scrollButton("Scroll tabs right", glyph: .chevronRight, id: "scroll-right-panel-tabs-right") {
                scrollTabs(by: 1, scroll)
            }
            .disabled(!metrics.canScrollRight)
        }
        .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.mutedForeground))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Scroll panel tabs"))
    }

    private func scrollButton(_ title: String, glyph: LucideGlyph, id: String,
                              action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspacePanelTabs.scrollButton")
        return Button(action: action) {
            LucideIcon(glyph, size: 14)
        }
        .help(Text(localized: title))
        .accessibilityLabel(Text(localized: title))
        .accessibilityIdentifier(id)
    }

    /// Scrolls by at least `max(120, 75% of the strip)`, landing on a tab edge.
    private func scrollTabs(by direction: CGFloat, _ scroll: ScrollViewProxy) {
        let offset = metrics.hiddenLeading
        let target = offset + direction * max(120, metrics.viewport * 0.75)
        let starts = panel.tabs.compactMap { tab in tabFrames[tab].map { (tab, $0.minX - metrics.content.minX) } }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            if direction > 0 {
                if let next = starts.first(where: { $0.1 >= target && $0.1 > offset + 1 }) {
                    scroll.scrollTo(next.0, anchor: .leading)
                } else {
                    scroll.scrollTo(AddSlot.id, anchor: .trailing)
                }
            } else if let previous = starts.last(where: { $0.1 <= target && $0.1 < offset - 1 }) {
                scroll.scrollTo(previous.0, anchor: .leading)
            } else if let first = panel.tabs.first {
                scroll.scrollTo(first, anchor: .leading)
            }
        }
    }

    private func tabButton(_ tab: WorkspacePanelTab) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspacePanelTabs.tabButton")
        let active = panel.selected == tab
        let title = panel.terminals[tab].map { WorkspacePanelTab.terminal($0.selectedPane).title } ?? titleForTab(tab)
        let index = panel.tabs.firstIndex(of: tab) ?? 0
        let toRight = Array(panel.tabs.dropFirst(index + 1))
        return PanelTabChip(title: title, glyph: tab.glyph, status: statusForTab(tab), active: active, id: tab.id,
                            select: { select(tab) }, close: { close([tab]) })
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: TabFrames.self, value: [tab: geometry.frame(in: .named(tabStrip))])
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named(tabStrip))
                .onChanged { reorder(tab, toward: $0.location) }
                .onEnded { reorder(tab, toward: $0.location) }
        )
        .contextMenu {
            if case .thread = tab, let openInMainView {
                Button("Open in main view") { openInMainView(tab) }
                    .accessibilityIdentifier("right-panel-tab-open-in-main-view")
            }
            Button("Close") { close([tab]) }
                .accessibilityIdentifier("right-panel-tab-close")
            Button("Close others") { close(panel.tabs.filter { $0 != tab }) }
                .accessibilityIdentifier("right-panel-tab-close-others")
                .disabled(panel.tabs.count <= 1)
            Button("Close to the right") { close(toRight) }
                .accessibilityIdentifier("right-panel-tab-close-to-right")
                .disabled(toRight.isEmpty)
            Button("Close all") { close(panel.tabs) }
                .accessibilityIdentifier("right-panel-tab-close-all")
        }
    }

    /// Reorders while dragging, as T3's sortable strip does: a tab trades places with a neighbor once the pointer
    /// crosses that neighbor's middle.
    private func reorder(_ tab: WorkspacePanelTab, toward location: CGPoint) {
        guard let from = panel.tabs.firstIndex(of: tab),
              let target = panel.tabs.first(where: { other in
                  other != tab && tabFrames[other].map { $0.minX <= location.x && location.x <= $0.maxX } == true
              }),
              let to = panel.tabs.firstIndex(of: target), let frame = tabFrames[target],
              to > from ? location.x >= frame.midX : location.x <= frame.midX else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { move(tab, target) }
    }

    private enum AddSlot: Hashable { case id }

    private struct TabScrollMetrics: Equatable {
        var viewport: CGFloat = 0
        /// The tab row in the strip's coordinates: `minX` goes negative as the strip scrolls.
        var content = CGRect.zero

        var hasOverflow: Bool { content.width - viewport > 1 }
        var hiddenLeading: CGFloat { hasOverflow ? max(0, -content.minX) : 0 }
        var hiddenTrailing: CGFloat { hasOverflow ? max(0, content.maxX - viewport) : 0 }
        var canScrollLeft: Bool { hiddenLeading > 1 }
        var canScrollRight: Bool { hiddenTrailing > 1 }
    }

    private struct TabFrames: PreferenceKey {
        static var defaultValue: [WorkspacePanelTab: CGRect] { [:] }
        static func reduce(value: inout [WorkspacePanelTab: CGRect], nextValue: () -> [WorkspacePanelTab: CGRect]) {
            DiagnosticActivity.shared.count("TabFrames.reduce")
            value.merge(nextValue(), uniquingKeysWith: { _, next in next })
        }
    }

    private struct TabContentFrame: PreferenceKey {
        static var defaultValue: CGRect { .zero }
        static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
            DiagnosticActivity.shared.count("TabContentFrame.reduce")
            value = nextValue()
        }
    }

    private struct TabViewportWidth: PreferenceKey {
        static var defaultValue: CGFloat { 0 }
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
            DiagnosticActivity.shared.count("TabViewportWidth.reduce")
            value = nextValue()
        }
    }
}

/// Hears a middle click inside the view it backs, which SwiftUI's buttons ignore. `handle` gets the point in the
/// view's flipped coordinates and returns whether it used the click.
struct MiddleClickArea: NSViewRepresentable {
    let handle: (CGPoint) -> Bool

    final class Anchor: NSView {
        override var isFlipped: Bool { true }
    }

    final class Coordinator {
        var monitor: Any?
        var handle: ((CGPoint) -> Bool)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        DiagnosticActivity.shared.count("MiddleClickArea.makeNSView")
        let anchor = Anchor()
        let coordinator = context.coordinator
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) {
            [weak anchor, weak coordinator] event in
            guard event.buttonNumber == 2, let anchor, let window = anchor.window, event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil, !anchor.isHiddenOrHasHiddenAncestor
            else { return event }
            let point = anchor.convert(event.locationInWindow, from: nil)
            // The visible part only: a row scrolled out of a clipping list keeps its frame under other views.
            return anchor.visibleRect.contains(point) && coordinator?.handle?(point) == true ? nil : event
        }
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) {
        DiagnosticActivity.shared.count("MiddleClickArea.updateNSView")
        context.coordinator.handle = context.environment.isEnabled ? handle : nil
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("MiddleClickArea.dismantleNSView")
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

extension View {
    /// Runs `action` for a middle click on the view, as a browser opens a link elsewhere. Nil leaves middle clicks
    /// alone.
    @ViewBuilder
    func onMiddleClick(perform action: (() -> Void)?) -> some View {
        let _ = DiagnosticActivity.shared.count("View.onMiddleClick")
        if let action {
            background(MiddleClickArea { _ in
                action()
                return true
            }
            .accessibilityHidden(true))
        } else {
            self
        }
    }
}

func panelIcon(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
    let _ = DiagnosticActivity.shared.count("panelIcon")
    return Button(action: action) {
        Image(systemName: icon)
    }
    .buttonStyle(T3IconButtonStyle())
    .help(Text(localized: title))
    .accessibilityLabel(Text(localized: title))
    .accessibilityIdentifier(id)
}

/// Right panel tab (RightPanelTabs.tsx RightPanelTab): h24, at most 144 wide, radius 6, 12pt, 6/8 side insets.
/// The 12pt surface icon sits in a 16pt close button and turns into × while the tab is hovered; the title carries
/// the full-title tooltip.
private struct PanelTabChip: View {
    let title: String
    let glyph: LucideGlyph
    let status: PanelTabStatus?
    let active: Bool
    let id: String
    let select: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false
    @State private var hoveringClose = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PanelTabChip.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 2) {
            Button(action: close) {
                LucideIcon(hovering ? .x : glyph, size: 12)
                    .frame(width: 16, height: 16)
                    .overlay(alignment: .topTrailing) {
                        if let status, !hovering {
                            Circle()
                                .fill(status.color(palette))
                                .frame(width: 6, height: 6)
                                .offset(x: 2, y: -2)
                                .accessibilityHidden(true)
                        }
                    }
                    .background(hoveringClose ? palette.muted : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringClose = $0 }
            .accessibilityLabel("Close \(title)")
            .accessibilityIdentifier("close-right-panel-\(id)")
            Button(action: select) {
                Text(verbatim: title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 112, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: title))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("right-panel-tab-\(id)")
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

/// Row in the empty right panel's "Open a surface" list (RightPanelTabs.tsx RightPanelEmptyState): h32, 10pt side
/// insets, radius 8, 14pt, accent at 60% on hover, 50% opacity when the surface is unavailable. Stack rows
/// `T3PanelLauncherRowStyle.spacing` apart.
struct T3PanelLauncherRowStyle: ButtonStyle {
    static let spacing: CGFloat = 2
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("T3PanelLauncherRowStyle.makeBody")
        Chrome(configuration: configuration, palette: T3Palette(colorScheme, t3Themes), isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isEnabled && (hovering || configuration.isPressed) ? palette.accentFill.opacity(0.6) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .opacity(isEnabled ? 1 : 0.5)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// Launcher row content: a 16pt icon in the text color, the title, and the key that opens the surface as a key cap.
struct T3PanelLauncherRowLabel: View {
    let title: String
    let glyph: LucideGlyph
    let shortcut: String

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3PanelLauncherRowLabel.body")
        HStack(spacing: 10) {
            LucideIcon(glyph, size: 16)
            Text(localized: title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            T3Kbd(shortcut)
        }
    }
}

/// Row in a T3 dropdown menu: min-h28, px8, radius 4, 14pt, muted icon and trailing shortcut letter.
struct T3MenuRowStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("T3MenuRowStyle.makeBody")
        Chrome(configuration: configuration, palette: T3Palette(colorScheme, t3Themes), isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovering || configuration.isPressed ? palette.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(RoundedRectangle(cornerRadius: 4))
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// Menu row content: icon, title and trailing shortcut.
struct T3MenuRowLabel: View {
    private enum Icon {
        case symbol(String)
        case lucide(LucideGlyph)
    }

    let title: String
    private let icon: Icon
    var shortcut: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(title: String, icon: String, shortcut: String? = nil) {
        self.title = title
        self.icon = .symbol(icon)
        self.shortcut = shortcut
    }

    /// T3's menu items draw their Lucide icon at 16pt, muted at 80%.
    init(title: String, glyph: LucideGlyph, shortcut: String? = nil) {
        self.title = title
        self.icon = .lucide(glyph)
        self.shortcut = shortcut
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3MenuRowLabel.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 8) {
            Group {
                switch icon {
                case .symbol(let name):
                    Image(systemName: name).t3Font(size: 13)
                case .lucide(let glyph):
                    LucideIcon(glyph, size: 16)
                }
            }
            .foregroundStyle(palette.mutedForeground.opacity(0.8))
            .frame(width: 16)
            Text(localized: title)
            Spacer(minLength: 12)
            if let shortcut {
                Text(shortcut)
                    .t3Font(size: 12, weight: .medium)
                    .tracking(1.2)
                    .foregroundStyle(palette.mutedForeground)
            }
        }
    }
}

/// Dropdown surface: glass fill, hairline border, radius 8, padding 4.
struct T3DropdownSurface: ViewModifier {
    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3DropdownSurface.body")
        content
            .padding(4)
            .t3PopupSurface()
    }
}
