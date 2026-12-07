import AppKit
import Carbon
import SwiftUI
import WebKit

/// The Browser surface of the right panel: a row of this thread's browser tabs, then the selected tab.
/// T3 Code gives each page its own right-panel tab; here the tabs stay inside the surface, drawn like those tabs.
struct BrowserPreviewView: View {
    @Binding var preview: ThreadBrowserPreview
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserPreviewView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(spacing: 0) {
            // The "+" follows the last tab, as in T3 Code's tab strip, until the tabs need to scroll.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    tabChips
                    newTabMenu
                    Spacer(minLength: 0)
                }
                HStack(spacing: 4) {
                    ScrollViewReader { scroll in
                        ScrollView(.horizontal) {
                            HStack(spacing: 4) { tabChips }
                        }
                        .scrollIndicators(.hidden)
                        .onChange(of: preview.selectedTabID, initial: true) { _, id in
                            if let id { scroll.scrollTo(id) }
                        }
                    }
                    newTabMenu
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .overlay(alignment: .bottom) { palette.border.opacity(0.6).frame(height: 1) }

            if let tab = preview.selectedTab {
                let inMiniPlayer = preview.miniPlayer?.tab.id == tab.id
                if inMiniPlayer || preview.floatingTab?.id == tab.id {
                    Text(inMiniPlayer ? "This tab is in the Mini Player." : "This tab is in a floating window.")
                        .t3Font(size: 14)
                        .foregroundStyle(palette.mutedForeground)
                        .multilineTextAlignment(.center)
                        .padding(32)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("browser-moved-tab")
                } else {
                    BrowserSessionView(session: tab, location: .panel(miniPlayer: { preview.openMiniPlayer() },
                                                                     popOut: { preview.undockSelectedTab() }))
                        .id(tab.id)
                }
            }
        }
    }

    private var tabChips: some View {
        let _ = DiagnosticActivity.shared.count("BrowserPreviewView.tabChips")
        return ForEach(preview.tabs) { tab in
            BrowserTabChip(tab: tab, selected: preview.selectedTabID == tab.id) {
                preview.selectTab(tab.id)
            } close: {
                preview.closeTab(tab.id)
            }
            .id(tab.id)
        }
    }

    /// Opens another tab in this thread, in the default or the alternate website-data profile.
    private var newTabMenu: some View {
        let _ = DiagnosticActivity.shared.count("BrowserPreviewView.newTabMenu")
        return T3MenuButton(placement: T3PopupPlacement(align: .end), items: {
            BrowserProfile.allCases.map { profile in
                .item(profile.label, verbatim: true,
                      identifier: "browser-new-tab-\(profile.rawValue.lowercased())") { preview.addTab(profile: profile) }
            }
        }) { _ in
            BrowserMenuIconLabel(glyph: .plus)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("New Browser Tab")
        .accessibilityLabel("New Browser Tab")
        .accessibilityIdentifier("browser-new-tab")
    }
}

/// Browser tab chip, drawn like T3 Code's right-panel tab: h24, radius 6, 12pt, the page icon turning into × on hover.
private struct BrowserTabChip: View {
    @ObservedObject var tab: BrowserPreviewSession
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false
    @State private var hoveringClose = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserTabChip.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let title = tab.pageURL?.host() ?? String(localized: "Browser")
        HStack(spacing: 2) {
            Button(action: close) {
                LucideIcon(hovering ? .x : .earth, size: 12)
                    .frame(width: 16, height: 16)
                    .background(hoveringClose ? palette.muted : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringClose = $0 }
            .accessibilityLabel("Close \(title) Tab")
            .accessibilityIdentifier("browser-close-tab-\(tab.id)")

            Button(action: select) {
                Text(verbatim: title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 112, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tab.profile == .standard ? title : "\(title) (\(tab.profile.label))")
            .accessibilityValue(tab.profile.label)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("browser-tab-\(tab.id)")
        }
        .t3Font(size: 12)
        .foregroundStyle(selected || hovering ? palette.foreground : palette.mutedForeground)
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 24)
        .background(selected ? palette.accentFill : hovering ? palette.accentFill.opacity(0.6) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onHover { hovering = $0 }
    }
}

struct BrowserSessionView: View {
    enum Location {
        case panel(miniPlayer: () -> Void, popOut: () -> Void)
        case window(dock: () -> Void)

        var surface: BrowserSurface {
            switch self {
            case .panel: .panel
            case .window: .window
            }
        }
    }

    @ObservedObject var session: BrowserPreviewSession
    let location: Location
    @FocusState private var addressFocused: Bool
    @State private var showingMenu = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private static let rowHeight: CGFloat = 40

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserSessionView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(spacing: 0) {
            controls(palette)
            BrowserPageContent(session: session, surface: location.surface, addressFocused: addressFocused)
        }
        .background(palette.canvas)
        .overlay {
            if showingMenu {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { showingMenu = false }
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showingMenu {
                BrowserMoreMenu(session: session, location: location) { showingMenu = false }
                    .padding(.top, (Self.rowHeight + 24) / 2 + 6)
                    .padding(.trailing, 8)
                    .transition(.opacity)
                    .background {
                        WindowKeyMonitor { event, _ in
                            guard event.keyCode == kVK_Escape else { return false }
                            showingMenu = false
                            return true
                        }
                    }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-preview")
    }

    /// T3 Code's PreviewChromeRow: navigation, a badge for a non-default profile, the address field, then the
    /// floating-preview button and the More menu, with the page-load progress along the bottom edge.
    private func controls(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserSessionView.controls")
        return HStack(spacing: 4) {
            HStack(spacing: 2) {
                browserIconButton(.arrowLeft, "Back", id: "browser-back", action: session.goBack)
                    .disabled(!session.canGoBack)
                browserIconButton(.arrowRight, "Forward", id: "browser-forward", action: session.goForward)
                    .disabled(!session.canGoForward)
                Button(action: session.reloadOrStop) {
                    BrowserRefreshGlyph(spinning: session.isLoading)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .help(Text(localized: session.isLoading ? "Stop" : "Refresh"))
                .accessibilityLabel(Text(localized: session.isLoading ? "Stop" : "Refresh"))
                .accessibilityIdentifier("browser-reload")
                .disabled(!session.canReload)
            }
            if session.profile != .standard {
                Text(verbatim: session.profile.label)
                    .t3Font(size: 12, weight: .medium)
                    .lineLimit(1)
                    .foregroundStyle(palette.foreground)
                    .padding(.horizontal, 3)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(palette.isDark ? palette.input.opacity(0.32) : palette.canvas,
                                in: RoundedRectangle(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(palette.input) }
                    .frame(maxWidth: 112)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .help(session.profile.label)
                    .accessibilityLabel("Browser Profile: \(session.profile.label)")
                    .accessibilityIdentifier("browser-profile")
            }
            BrowserAddressField(session: session, focused: $addressFocused)
            switch location {
            case let .panel(miniPlayer, _):
                browserIconButton(.pictureInPicture2, "Float preview over chat", id: "browser-open-mini",
                                  action: miniPlayer)
                    .disabled(session.isUnreachable)
            case .window(let dock):
                browserIconButton(.panelRight, "Open in right panel", id: "browser-dock", action: dock)
            }
            Button { showingMenu.toggle() } label: {
                LucideIcon(.ellipsisVertical, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 24, active: showingMenu))
            .help(Text(localized: "More"))
            .accessibilityLabel(Text(localized: "Preview menu"))
            .accessibilityIdentifier("browser-more")
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .overlay(alignment: .bottom) { palette.border.opacity(0.6).frame(height: 1) }
        .overlay(alignment: .bottom) { BrowserLoadingBar(loading: session.isLoading) }
    }
}

/// T3 Code's ghost address bar: 28pt, no border until focused, a faint fill on hover, and an
/// "Open in system browser" button at its end while the pointer is over it.
private struct BrowserAddressField: View {
    @ObservedObject var session: BrowserPreviewSession
    var focused: FocusState<Bool>.Binding
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserAddressField.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let isFocused = focused.wrappedValue
        HStack(spacing: 0) {
            TextField("Search or enter URL", text: $session.address)
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .focused(focused)
                .accessibilityLabel(Text(localized: "Search or enter URL"))
                .accessibilityIdentifier("browser-address")
                .onSubmit(session.openAddress)
                .padding(.leading, 9)
                .padding(.trailing, 4)
            if let url = session.pageURL, !isFocused {
                Button { NSWorkspace.shared.open(url) } label: {
                    LucideIcon(.externalLink, size: 14)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .help(Text(localized: "Open in system browser"))
                .accessibilityLabel(Text(localized: "Open in system browser"))
                .accessibilityIdentifier("browser-open-external")
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .padding(.trailing, 2)
            }
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(isFocused ? palette.canvas : hovering ? palette.muted.opacity(0.4) : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 8).strokeBorder(palette.ring)
                RoundedRectangle(cornerRadius: 8).inset(by: 1).strokeBorder(palette.ring.opacity(0.24), lineWidth: 3)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
    }
}

/// RefreshCw that spins while the page loads (T3 Code's RefreshIcon).
private struct BrowserRefreshGlyph: View {
    let spinning: Bool

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserRefreshGlyph.body")
        if spinning {
            TimelineView(.animation) { context in
                LucideIcon(.refreshCw, size: 14)
                    .rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
            }
        } else {
            LucideIcon(.refreshCw, size: 14)
        }
    }
}

/// The 2pt primary bar along the bottom of the controls while a page loads.
private struct BrowserLoadingBar: View {
    let loading: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var progress: CGFloat = 0.04
    @State private var visible = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserLoadingBar.body")
        let palette = T3Palette(colorScheme, t3Themes)
        UnevenRoundedRectangle(bottomTrailingRadius: 1, topTrailingRadius: 1)
            .fill(palette.primary)
            .shadow(color: palette.ring, radius: 3)
            .frame(height: 2)
            .scaleEffect(x: progress, y: 1, anchor: .leading)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: loading, initial: true) { _, loading in
                if loading {
                    progress = 0.04
                    visible = true
                    withAnimation(.timingCurve(0.1, 0.5, 0.2, 1, duration: 5.3)) { progress = 0.9 }
                } else if visible {
                    withAnimation(.easeOut(duration: 0.15)) { progress = 1 }
                    withAnimation(.easeOut(duration: 0.15).delay(0.22)) { visible = false }
                }
            }
    }
}

/// T3 Code's PreviewMoreMenu, limited to what this browser does.
private struct BrowserMoreMenu: View {
    @ObservedObject var session: BrowserPreviewSession
    let location: BrowserSessionView.Location
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings

    /// A focused browser page: what keybindings' `when` clauses see there.
    static let keybindingContext = KeybindingContext(previewFocus: true, previewOpen: true)

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserMoreMenu.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 0) {
            row("Find on page", shortcut: keybindings.label(for: .previewFind, in: Self.keybindingContext),
                id: "browser-find", action: session.openFind)
            row("Hard reload", id: "browser-hard-reload", action: session.hardReload)
                .disabled(!session.canReload)
            switch location {
            case .panel(_, let popOut):
                row("Open separate preview window", id: "browser-undock", action: popOut)
            case .window(let dock):
                row("Close separate preview window", id: "browser-close-window", action: dock)
            }
            separator(palette)
            HStack(spacing: 8) {
                Text("Zoom")
                Spacer(minLength: 16)
                HStack(spacing: 4) {
                    zoomButton(.minus, "Zoom out", id: "browser-zoom-out", outline: true, action: session.zoomOut)
                        .disabled(!session.canZoomOut)
                    Text(verbatim: "\(session.zoom)%")
                        .t3Font(size: 12)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                        .frame(minWidth: 48)
                        .accessibilityHidden(true)
                    zoomButton(.plus, "Zoom in", id: "browser-zoom-in", outline: true, action: session.zoomIn)
                        .disabled(!session.canZoomIn)
                    zoomButton(.rotateCcw, "Reset zoom", id: "browser-reset-zoom", outline: false, action: session.resetZoom)
                        .accessibilityValue("\(session.zoom)%")
                }
            }
            .t3Font(size: 14)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 28)
            separator(palette)
            Text("Profile: \(session.profile.label)")
                .t3Font(size: 12, weight: .medium)
                .foregroundStyle(palette.mutedForeground)
                .lineLimit(1)
                .frame(maxWidth: 256, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .accessibilityIdentifier("browser-menu-profile")
            row("Clear cookies", id: "browser-clear-cookies", action: session.clearCookies)
            row("Clear cache", id: "browser-clear-cache", action: session.clearCache)
        }
        .buttonStyle(T3MenuRowStyle())
        .frame(minWidth: 160)
        .fixedSize()
        .modifier(T3DropdownSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-menu")
    }

    private func row(_ title: String, shortcut: String? = nil, id: String, action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserMoreMenu.row")
        return Button {
            dismiss()
            action()
        } label: {
            HStack(spacing: 16) {
                Text(localized: title)
                Spacer(minLength: 0)
                if let shortcut {
                    Text(verbatim: shortcut)
                        .t3Font(size: 12, weight: .medium)
                        .tracking(1.2)
                        .foregroundStyle(T3Palette(colorScheme, t3Themes).secondaryLabel)
                }
            }
        }
        .accessibilityIdentifier(id)
    }

    private func separator(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserMoreMenu.separator")
        return palette.border.frame(height: 1).padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func zoomButton(_ glyph: LucideGlyph, _ title: String, id: String, outline: Bool,
                            action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserMoreMenu.zoomButton")
        return Button(action: action) {
            LucideIcon(glyph, size: 14)
        }
        .buttonStyle(BrowserSmallIconButtonStyle(outline: outline))
        .accessibilityLabel(Text(localized: title))
        .accessibilityIdentifier(id)
    }
}

/// 24pt outline (or ghost) icon button inside a menu row.
private struct BrowserSmallIconButtonStyle: ButtonStyle {
    var outline: Bool
    var round = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserSmallIconButtonStyle.makeBody")
        Chrome(configuration: configuration, outline: outline, radius: round ? 12 : 8,
               palette: T3Palette(colorScheme, t3Themes), isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let outline: Bool
        let radius: CGFloat
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            let shape = RoundedRectangle(cornerRadius: radius)
            configuration.label
                .foregroundStyle(outline || hovering ? palette.foreground : palette.mutedForeground)
                .frame(width: 24, height: 24)
                .background(fill, in: shape)
                .overlay { if outline { shape.strokeBorder(palette.outlineBorder) } }
                .contentShape(shape)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }

        private var fill: Color {
            if outline {
                return hovering ? (palette.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF4F4F5, opacity: 0.5))
                    : palette.outlineFill
            }
            return hovering || configuration.isPressed ? palette.accentFill : .clear
        }
    }
}

/// Menu trigger label that looks like a 24pt ghost icon button.
private struct BrowserMenuIconLabel: View {
    let glyph: LucideGlyph
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserMenuIconLabel.body")
        let palette = T3Palette(colorScheme, t3Themes)
        LucideIcon(glyph, size: 14)
            .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
            .frame(width: 24, height: 24)
            .background(hovering ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
    }
}

struct BrowserPageContent: View {
    @ObservedObject var session: BrowserPreviewSession
    let surface: BrowserSurface
    var addressFocused = false
    @FocusState private var findFocused: Bool
    @Environment(\.keybindings) private var keybindings

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserPageContent.body")
        page
            .overlay(alignment: .topTrailing) {
                BrowserZoomIndicator(zoom: session.zoom).padding(12)
            }
            .overlay(alignment: surface == .miniPlayer ? .bottomTrailing : .topTrailing) {
                BrowserNoticeToast(session: session)
                    .padding(surface == .miniPlayer ? 8 : 16)
                    .padding(.top, surface != .miniPlayer && session.find != nil ? 48 : 0)
            }
            .overlay(alignment: surface == .miniPlayer ? .bottomTrailing : .topTrailing) {
                findBar.padding(surface == .miniPlayer ? 8 : 12)
            }
            .background { WindowKeyMonitor(handle: handleFindKey) }
    }

    private var page: some View {
        let _ = DiagnosticActivity.shared.count("BrowserPageContent.page")
        return ZStack {
            if case let .unreachable(url, message, domain, code) = session.problem {
                BrowserUnreachableView(url: url, reason: browserFriendlyError(domain: domain, code: code, message: message),
                                       errorCode: "\(domain) \(code)", compact: surface == .miniPlayer,
                                       reload: session.reloadOrStop)
                    .id(session.problem)
            } else {
                let empty = session.pageURL == nil && !session.isLoading
                BrowserWebView(session: session, surface: surface)
                    .opacity(empty ? 0 : 1)
                    .accessibilityHidden(empty)
                    .allowsHitTesting(!empty)
                if empty {
                    if surface == .miniPlayer {
                        Text("Open a URL in the Browser panel.")
                            .t3Font(size: 14)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                    } else {
                        BrowserEmptyState()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var findBar: some View {
        let _ = DiagnosticActivity.shared.count("BrowserPageContent.findBar")
        if let find = session.find {
            BrowserFindBar(session: session, find: find, focused: $findFocused)
                .task(id: find.focusRequest) {
                    await Task.yield()
                    guard !Task.isCancelled, session.find?.focusRequest == find.focusRequest,
                          session.surface == surface else { return }
                    if findFocused { (session.webView.window?.firstResponder as? NSTextView)?.selectAll(nil) }
                    else { findFocused = true }
                }
        }
    }

    private func handleFindKey(_ event: NSEvent, window: NSWindow) -> Bool {
        guard session.surface == surface, window.attachedSheet == nil, NSApp.modalWindow == nil,
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let editingField = (window.firstResponder as? NSTextView)?.isFieldEditor == true
        let editingFindField = editingField && findFocused
        if session.hasPageFocus(in: window) || editingFindField || (editingField && addressFocused),
           keybindings.command(for: event, in: BrowserMoreMenu.keybindingContext) == .previewFind {
            if editingFindField { (window.firstResponder as? NSTextView)?.selectAll(nil) }
            else { session.openFind() }
            return true
        }
        guard editingFindField else { return false }
        switch Int(event.keyCode) {
        case kVK_Escape where modifiers.isEmpty:
            session.closeFind(returningFocus: true)
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard modifiers.isEmpty || modifiers == .shift else { return false }
            session.stepFind(backward: modifiers == .shift)
            return true
        default:
            return false
        }
    }
}

/// T3 Code's PreviewFindBar: a 36pt glass field floating over the page, at most 352pt wide.
private struct BrowserFindBar: View {
    @ObservedObject var session: BrowserPreviewSession
    let find: BrowserPageFind
    var focused: FocusState<Bool>.Binding
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserFindBar.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let noMatches = !find.query.isEmpty && (find.status == .noMatches || find.status == .unavailable)
        let shape = RoundedRectangle(cornerRadius: 16)
        HStack(spacing: 2) {
            TextField("Find in page", text: Binding(get: { session.find?.query ?? "" }, set: session.editFindQuery))
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .foregroundStyle(noMatches ? palette.destructive : palette.foreground)
                .focused(focused)
                .accessibilityLabel(Text(localized: "Find in page"))
                .accessibilityIdentifier("browser-find-query")
                .padding(.leading, 12)
                .padding(.trailing, 4)
            if let status = find.status.label {
                // Read out like T3 Code's live match count; nothing is drawn.
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityLabel(Text(localized: status))
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier("browser-find-status")
            }
            findButton(.chevronUp, "Previous match", id: "browser-find-previous") {
                session.stepFind(backward: true)
            }
            .disabled(find.status != .match)
            findButton(.chevronDown, "Next match", id: "browser-find-next") {
                session.stepFind(backward: false)
            }
            .disabled(find.status != .match)
            findButton(.x, "Close find", id: "browser-find-close") {
                session.closeFind(returningFocus: true)
            }
        }
        .padding(.trailing, 6)
        .frame(height: 36)
        .frame(maxWidth: 352)
        .background(.ultraThinMaterial, in: shape)
        .background(palette.dropdownGlass, in: shape)
        .overlay {
            shape.strokeBorder(focused.wrappedValue ? palette.foreground.opacity(0.18) : palette.dropdownBorder)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(palette.isDark ? 0.5 : 0.12), radius: 12, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(localized: "Find in page"))
        .accessibilityIdentifier("browser-find-bar")
    }

    private func findButton(_ glyph: LucideGlyph, _ title: String, id: String,
                            action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserFindBar.findButton")
        return Button(action: action) {
            LucideIcon(glyph, size: 14)
        }
        .buttonStyle(BrowserSmallIconButtonStyle(outline: false, round: true))
        .help(Text(localized: title))
        .accessibilityLabel(Text(localized: title))
        .accessibilityIdentifier(id)
    }
}

private extension BrowserPageFind.Status {
    var label: String? {
        switch self {
        case .idle: nil
        case .loading: "Waiting for the page to load…"
        case .searching: "Searching…"
        case .match: "Match found"
        case .noMatches: "No matches"
        case .unavailable: "Find on page isn’t available for this page."
        }
    }
}

/// "110%" for 1.5 s after the zoom changes (T3 Code's ZoomIndicator).
private struct BrowserZoomIndicator: View {
    let zoom: Int
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var changes = 0
    @State private var visible = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserZoomIndicator.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Text(verbatim: "\(zoom)%")
            .t3Font(size: 12, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .background(palette.popover.opacity(0.95), in: Capsule())
            .overlay { Capsule().strokeBorder(palette.border.opacity(0.7)) }
            .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
            .opacity(visible ? 1 : 0)
            .offset(y: visible ? 0 : -4)
            .allowsHitTesting(false)
            .accessibilityHidden(!visible)
            .accessibilityIdentifier("browser-zoom-indicator")
            .onChange(of: zoom) { _, _ in changes += 1 }
            .task(id: changes) {
                guard changes > 0 else { return }
                withAnimation(.easeOut(duration: 0.2)) { visible = true }
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { visible = false }
            }
    }
}

/// A short-lived error toast over the page, for an address that can't open and other page notices.
private struct BrowserNoticeToast: View {
    struct Toast: Equatable {
        let id = UUID()
        let title: String
        let detail: String?
    }

    @ObservedObject var session: BrowserPreviewSession
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var toast: Toast?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserNoticeToast.body")
        let palette = T3Palette(colorScheme, t3Themes)
        ZStack {
            if let toast {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        LucideIcon(.circleAlert, size: 16)
                            .foregroundStyle(palette.destructive)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                        Text(localized: toast.title)
                            .t3Font(size: 14, weight: .medium)
                            .foregroundStyle(palette.foreground)
                    }
                    if let detail = toast.detail {
                        Text(localized: detail)
                            .t3Font(size: 14)
                            .foregroundStyle(palette.mutedForeground)
                            .textSelection(.enabled)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
                .padding(.trailing, 24)
                .padding(.vertical, 12)
                .frame(maxWidth: 360, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                .background(palette.dropdownGlass, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.dropdownBorder) }
                .shadow(color: .black.opacity(0.25), radius: 16, y: 10)
                .onTapGesture { self.toast = nil }
                .transition(.opacity.combined(with: .move(edge: .trailing)))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("browser-error")
            }
        }
        .animation(.easeOut(duration: 0.25), value: toast)
        .onChange(of: session.noticeCount) { _, _ in
            guard case let .notice(title, detail) = session.problem else { return }
            toast = Toast(title: title, detail: detail)
        }
        .task(id: toast?.id) {
            guard toast != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { toast = nil }
        }
    }
}

/// T3 Code's PreviewEmptyState with no recent pages or local servers to list.
private struct BrowserEmptyState: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserEmptyState.body")
        let palette = T3Palette(colorScheme, t3Themes)
        GeometryReader { geometry in
            ScrollView {
                emptyState(palette)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-empty-state")
    }

    /// A 36pt bordered globe tile with two tilted copies behind it, then the title and the hint.
    private func emptyState(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserEmptyState.emptyState")
        return VStack(spacing: 0) {
            ZStack {
                tile(palette).scaleEffect(0.84, anchor: .bottomLeading).rotationEffect(.degrees(-10), anchor: .bottomLeading)
                    .offset(x: -2, y: -1)
                tile(palette).scaleEffect(0.84, anchor: .bottomTrailing).rotationEffect(.degrees(10), anchor: .bottomTrailing)
                    .offset(x: 2, y: -1)
                tile(palette)
                    .overlay { LucideIcon(.globe, size: 18).foregroundStyle(palette.mutedForeground) }
                    .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
            }
            .accessibilityHidden(true)
            .padding(.bottom, 24)
            Text("No preview yet")
                .t3Font(size: 20, weight: .semibold)
                .foregroundStyle(palette.foreground)
            Text("Type a URL above, or run a dev script. Local servers this thread starts will show up here automatically.")
                .t3Font(size: 14)
                .lineSpacing(3)
                .foregroundStyle(palette.mutedForeground)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 384)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func tile(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("BrowserEmptyState.tile")
        return RoundedRectangle(cornerRadius: 8)
            .fill(palette.card)
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
            .frame(width: 36, height: 36)
    }
}

/// T3 Code's PreviewUnreachable page.
private struct BrowserUnreachableView: View {
    let url: URL
    let reason: String
    let errorCode: String
    let compact: Bool
    let reload: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var showsDetails = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserUnreachableView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let host = url.host(percentEncoded: false).map { name in url.port.map { "\(name):\($0)" } ?? name }
            ?? url.absoluteString
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    BrowserErrorGlyph()
                        .stroke(style: StrokeStyle(lineWidth: 2.5 * 48 / 64, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(palette.mutedForeground.opacity(0.7))
                        .frame(width: 48, height: 48)
                        .accessibilityHidden(true)
                        .padding(.bottom, 24)
                    Text("This site can’t be reached")
                        .t3Font(size: 24, weight: .semibold)
                        .foregroundStyle(palette.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 12)
                    (Text(verbatim: host).fontWeight(.semibold).foregroundColor(palette.foreground)
                        + Text(String(localized: ": \(reason).")))
                        .t3Font(size: 14)
                        .lineSpacing(5)
                        .foregroundStyle(palette.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    if showsDetails {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Try:")
                                .fontWeight(.medium)
                                .foregroundStyle(palette.foreground)
                                .padding(.bottom, 4)
                            ForEach(["Checking your connection", "Confirming the dev server is running",
                                     "Checking the proxy and the firewall"], id: \.self) { tip in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(verbatim: "•")
                                    Text(localized: tip).fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.leading, 6)
                                .foregroundStyle(palette.mutedForeground)
                            }
                        }
                        .t3Font(size: 14)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.muted.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
                        .padding(.top, 24)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("browser-error-tips")
                    }
                    Text(verbatim: errorCode.uppercased())
                        .t3Font(size: 12)
                        .tracking(0.3)
                        .foregroundStyle(palette.mutedForeground.opacity(0.7))
                        .textSelection(.enabled)
                        .padding(.top, 32)
                        .accessibilityIdentifier("browser-error-code")
                    Spacer(minLength: 32)
                    HStack(spacing: 8) {
                        Button(showsDetails ? "Hide details" : "Details") { showsDetails.toggle() }
                            .buttonStyle(T3ButtonStyle(kind: .outline))
                            .accessibilityIdentifier("browser-error-details")
                        Spacer(minLength: 0)
                        Button("Reload", action: reload)
                            .buttonStyle(T3ButtonStyle(kind: .primary))
                            .accessibilityIdentifier("browser-error-reload")
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, compact ? 48 : 64)
                .frame(maxWidth: 576)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height)
            }
        }
        .background(T3Palette(colorScheme, t3Themes).canvas)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-unreachable")
    }
}

/// The crossed-out page T3 Code draws for an unreachable site (64×64 outline).
private struct BrowserErrorGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        DiagnosticActivity.shared.count("BrowserErrorGlyph.path")
        let scale = min(rect.width, rect.height) / 64
        var path = Path()
        path.addLines([CGPoint(x: 16, y: 12), CGPoint(x: 48, y: 12), CGPoint(x: 48, y: 52), CGPoint(x: 16, y: 52)])
        path.closeSubpath()
        for (y, x) in [(22.0, 42.0), (30, 36), (38, 40)] {
            path.move(to: CGPoint(x: 22, y: y))
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.move(to: CGPoint(x: 52, y: 8))
        path.addLine(to: CGPoint(x: 12, y: 56))
        return path.applying(CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

/// T3 Code's wording for common load failures; other errors keep the system's description.
func browserFriendlyError(domain: String, code: Int, message: String) -> String {
    if domain == NSURLErrorDomain {
        switch code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return String(localized: "DNS address could not be found")
        case NSURLErrorCannotConnectToHost:
            return String(localized: "Connection refused")
        case NSURLErrorNetworkConnectionLost:
            return String(localized: "Connection was reset")
        case NSURLErrorTimedOut:
            return String(localized: "Connection timed out")
        case NSURLErrorNotConnectedToInternet:
            return String(localized: "No internet connection")
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot:
            return String(localized: "Certificate authority is not trusted")
        case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid:
            return String(localized: "Certificate is expired or not yet valid")
        case NSURLErrorHTTPTooManyRedirects:
            return String(localized: "Too many redirects")
        default:
            break
        }
    }
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    let reason = trimmed.hasSuffix(".") || trimmed.hasSuffix("。") ? String(trimmed.dropLast()) : trimmed
    return reason.isEmpty ? String(localized: "Network error") : reason
}

/// 24pt ghost icon button with a 14pt Lucide glyph (T3 Code's `size="icon-xs"`).
private func browserIconButton(_ glyph: LucideGlyph, _ title: String, id: String,
                               action: @escaping () -> Void) -> some View {
    let _ = DiagnosticActivity.shared.count("browserIconButton")
    return Button(action: action) {
        LucideIcon(glyph, size: 14)
    }
    .buttonStyle(T3IconButtonStyle(size: 24))
    .help(Text(localized: title))
    .accessibilityLabel(Text(localized: title))
    .accessibilityIdentifier(id)
}

private extension BrowserPreviewSession {
    var isUnreachable: Bool {
        if case .unreachable = problem { return true }
        return false
    }
}

struct BrowserWebView: NSViewRepresentable {
    @ObservedObject var session: BrowserPreviewSession
    let surface: BrowserSurface

    func makeNSView(context: Context) -> NSView {
        DiagnosticActivity.shared.count("BrowserWebView.makeNSView")
        return NSView()
    }

    func updateNSView(_ host: NSView, context: Context) {
        DiagnosticActivity.shared.count("BrowserWebView.updateNSView")
        let webView = session.webView
        guard session.surface == surface, webView.superview !== host else { return }
        host.subviews = []
        webView.removeFromSuperview()
        webView.frame = host.bounds
        webView.autoresizingMask = [.width, .height]
        host.addSubview(webView)
    }

    static func dismantleNSView(_ host: NSView, coordinator: ()) {
        DiagnosticActivity.shared.count("BrowserWebView.dismantleNSView")
        host.subviews = []
    }
}
