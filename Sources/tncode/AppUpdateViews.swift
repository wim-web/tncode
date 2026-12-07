import SwiftUI

/// T3 Code's SidebarUpdatePill: a round button at the end of the sidebar footer. It checks for updates, downloads
/// one, then restarts to install it. While an update is under way it is filled, and hovering it shows the changes.
struct SidebarUpdateButton: View {
    @ObservedObject var updater: AppUpdater
    @State private var hoveringButton = false
    @State private var hoveringNotes = false
    @State private var showingNotes = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarUpdateButton.body")
        let state = updater.state
        let presentation = SidebarUpdatePresentation(state: state)
        Button { act(state, presentation) } label: {
            SidebarUpdateIcon(icon: presentation.icon, percent: state.downloadPercent)
        }
        .buttonStyle(SidebarUpdateButtonStyle(filled: presentation.showsUpdate, disabled: presentation.disabled))
        .modifier(AppUpdateHelp(text: presentation.showsReleaseNotes ? nil
                                       : [presentation.tooltip, presentation.tooltipDetail].compactMap { $0 }
                                           .joined(separator: "\n")))
        .accessibilityLabel(Text(verbatim: [presentation.tooltip, presentation.tooltipDetail].compactMap { $0 }
            .joined(separator: ": ")))
        .accessibilityIdentifier("sidebar-update")
        .onHover { hoveringButton = $0 }
        .task(id: hoveringButton || hoveringNotes) { await followHover(notes: presentation.showsReleaseNotes) }
        .onChange(of: presentation.showsReleaseNotes) { _, shows in
            if !shows { showingNotes = false }
        }
        .t3Popup(isPresented: $showingNotes, placement: T3PopupPlacement(side: .top, align: .center),
                 backdrop: false) {
            SidebarUpdateReleaseNotes(state: state, tooltip: presentation.tooltip)
                .onHover { hoveringNotes = $0 }
        }
    }

    private func act(_ state: AppUpdateState, _ presentation: SidebarUpdatePresentation) {
        // aria-disabled: the tooltip still says why, but the click does nothing.
        guard !presentation.disabled else { return }
        switch state.action {
        case .download: Task { await updater.download(notify: true) }
        case .install: updater.requestInstall(from: .workspace)
        case .none: Task { await updater.check(manual: true) }
        }
    }

    /// The notes open on hover after Base UI's 300 ms and close 150 ms after the pointer leaves both the button
    /// and the notes, so it can cross over to their link.
    private func followHover(notes: Bool) async {
        if hoveringButton || hoveringNotes {
            guard notes, !showingNotes else { return }
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { showingNotes = true }
        } else if showingNotes {
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { showingNotes = false }
        }
    }
}

/// `.help` when there is something to say; the sidebar button shows its release notes instead.
struct AppUpdateHelp: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("AppUpdateHelp.body")
        if let text { content.help(Text(verbatim: text)) } else { content }
    }
}

/// `size-8 rounded-full`: the control surface while an update is under way, else the sidebar icon colour; the row
/// hover fill when it can be clicked, and 60% when an idle button cannot.
private struct SidebarUpdateButtonStyle: ButtonStyle {
    let filled: Bool
    let disabled: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarUpdateButtonStyle.makeBody")
        Chrome(configuration: configuration, filled: filled, disabled: disabled, palette: T3Palette(colorScheme, t3Themes))
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let filled: Bool
        let disabled: Bool
        let palette: T3Palette
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            let hovered = hovering && !disabled
            configuration.label
                .foregroundStyle(filled || hovered ? palette.sidebarForeground : palette.sidebarIcon)
                .frame(width: 32, height: 32)
                .background(Circle().fill(hovered ? palette.rowHover : filled ? palette.sidebarAccent : .clear))
                .contentShape(Circle())
                .opacity(disabled && !filled ? 0.6 : 1)
                .onHover { hovering = $0 }
        }
    }
}

/// DesktopUpdateStatusIcon: refresh (spinning while it checks), download with a dot, download inside a progress
/// ring, or rotate with a check badge once the update is ready.
private struct SidebarUpdateIcon: View {
    let icon: SidebarUpdatePresentation.Icon
    let percent: Double?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarUpdateIcon.body")
        let palette = T3Palette(colorScheme, t3Themes)
        switch icon {
        case .idle:
            LucideIcon(.refreshCw)
        case .checking:
            SidebarUpdateCheckingGlyph()
        case .available:
            LucideIcon(.download)
                .overlay(alignment: .topTrailing) {
                    Circle().fill(.foreground)
                        .frame(width: 6, height: 6)
                        .background(Circle().fill(palette.sidebarAccent).padding(-2))
                        .offset(x: 2, y: -2)
                }
        case .downloading:
            ZStack {
                Circle().stroke(.foreground.opacity(0.22), lineWidth: 1.5)
                Circle()
                    .trim(from: 0, to: min(1, max(0, (percent ?? 0) / 100)))
                    .stroke(.foreground, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.3), value: percent)
                LucideIcon(.download)
            }
            .frame(width: 28, height: 28)
        case .downloaded:
            LucideIcon(.rotateCw)
                .overlay(alignment: .bottomTrailing) {
                    ZStack {
                        Circle().fill(palette.foreground)
                        LucideShape(glyph: .check)
                            .stroke(palette.canvas, style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                            .frame(width: 8, height: 8)
                    }
                    .frame(width: 10, height: 10)
                    .background(Circle().fill(palette.canvas).padding(-2))
                    .offset(x: 4, y: 4)
                }
        }
    }
}

/// RefreshIcon with `refreshing`: turns once a second, and stays still with reduced motion.
private struct SidebarUpdateCheckingGlyph: View {
    @State private var angle = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarUpdateCheckingGlyph.body")
        LucideIcon(.refreshCw)
            .rotationEffect(.degrees(angle))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { angle = 360 }
            }
    }
}

/// SidebarUpdateReleaseNotes: what the update is, then the changes since this build and a link to GitHub.
private struct SidebarUpdateReleaseNotes: View {
    let state: AppUpdateState
    let tooltip: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarUpdateReleaseNotes.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if state.status == .available, let offer = state.offer {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Update ready to download")
                            .t3Font(size: 14, weight: .medium)
                        Text(verbatim: "\(offer.latest.version) · "
                             + AppReleaseAge.label(for: offer.latest.publishedAt, now: Date()))
                            .t3Font(size: 12)
                            .foregroundStyle(palette.mutedForeground)
                    }
                } else {
                    Text(verbatim: tooltip)
                        .t3Font(size: 14, weight: .medium)
                }
            }
            .foregroundStyle(palette.foreground)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            if let offer = state.offer {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(offer.shownChanges.enumerated()), id: \.offset) { _, change in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: "•")
                            Text(verbatim: change)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .t3Font(size: 12)
                .lineSpacing(2)
                .foregroundStyle(palette.foreground.opacity(0.9))
                .padding(.top, 12)
                .padding(.horizontal, 4)
                SidebarUpdateReleaseLink(offer: offer)
                    .padding(.top, 4)
                    .padding(.horizontal, 4)
            }
        }
        .padding(8)
        .frame(width: 320, alignment: .leading)
        .t3PopupSurface()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Update release notes")
        .accessibilityIdentifier("sidebar-update-notes")
    }
}

/// "View release on GitHub", or "N more changes on GitHub" when the list left some out, with an external-link icon.
private struct SidebarUpdateReleaseLink: View {
    let offer: AppUpdateOffer
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarUpdateReleaseLink.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let omitted = offer.omittedChangeCount
        Button {
            NSWorkspace.shared.open(omitted == 0 ? offer.latest.pageURL : AppUpdateOffer.releasesPage)
        } label: {
            HStack(spacing: 4) {
                Text(omitted == 0 ? String(localized: "View release on GitHub")
                     : omitted == 1 ? String(localized: "1 more change on GitHub")
                     : String(localized: "\(omitted) more changes on GitHub"))
                    .underline(hovering)
                LucideIcon(.externalLink, size: 12)
            }
            .t3Font(size: 12)
            .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityIdentifier("sidebar-update-release-link")
    }
}

/// The confirmation before the app quits to install, shown over the window that asked for it.
struct AppUpdateInstallDialog: ViewModifier {
    @ObservedObject var updater: AppUpdater
    let origin: AppUpdater.InstallRequest.Origin

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("AppUpdateInstallDialog.body")
        content.t3ConfirmDialog(
            item: Binding(get: { updater.installRequest?.origin == origin ? updater.installRequest : nil },
                          set: { if $0 == nil { updater.installRequest = nil } }),
            title: { $0.title },
            message: { _ in
                String(localized: "Any running tasks will be interrupted. Make sure you're ready before continuing.")
            },
            identifier: { _ in "install-update" }
        ) { _ in
            updater.install()
        }
    }
}
