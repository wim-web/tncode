import AppKit
import SwiftUI

// GitActionsControl in Thread details: the split control (quick action, hairline, chevron menu), its running
// and success rows, and "Initialize Git" in a folder that is not a repository.

struct ThreadGitActionsControl: View {
    @ObservedObject var store: GitActionsStore
    let model: WorkspaceModel
    let context: GitActionsContext
    /// The folder's status with the open pull request filled in; nil until the first read.
    let status: GitActionsStatus?
    let statusError: String?
    @State private var menuOpen = false
    @State private var hoveringGroup = false
    @State private var hoveringPrimary = false
    @State private var hoveringSecondary = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadGitActionsControl.body")
        if status?.isRepo == false {
            initializeRow
        } else {
            group
        }
    }

    private var busy: Bool { store.isBusy(context.directory) }

    // MARK: Split control

    private var group: some View {
        let _ = DiagnosticActivity.shared.count("ThreadGitActionsControl.group")
        let palette = T3Palette(colorScheme, t3Themes)
        let fill = palette.detailsRowFill
        let directory = context.directory
        let quick = GitQuickAction.resolve(status, busy: busy)
        let items = GitActionMenuItem.items(status, busy: busy)
        let notice = GitActionsMenuNotice(status)
        let canPublish = GitActionMenuItem.canPublish(status)
        let hasMenu = GitActionMenuItem.menuHasContent(items, notice: notice, statusError: statusError, canPublish: canPublish)
        let run = store.runs[directory]
        let success = store.successes[directory]
        return HStack(spacing: 0) {
            Group {
                if let run {
                    GitActionsRunningContent(run: run)
                        .modifier(GitActionsPrimaryChrome(multiline: true))
                        .accessibilityElement(children: .combine)
                } else if let success {
                    GitActionsSuccessContent(success: success)
                        .modifier(GitActionsPrimaryChrome(multiline: true))
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.updatesFrequently)
                } else if quick.disabled {
                    GitActionsQuickLabel(action: quick)
                        .modifier(GitActionsPrimaryChrome(multiline: false))
                        .background(hoveringPrimary ? fill : .clear,
                                    in: UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8))
                        .opacity(0.64)
                        .help(Text(verbatim: quick.hint ?? String(localized: "This action is currently unavailable.")))
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(Text(verbatim: quick.hint ?? ""))
                        .onHover { hoveringPrimary = $0 }
                } else {
                    Button { perform(quick) } label: {
                        GitActionsQuickLabel(action: quick)
                            .modifier(GitActionsPrimaryChrome(multiline: false))
                            .background(hoveringPrimary ? fill : .clear,
                                        in: UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(GitActionsPressStyle())
                    .disabled(busy)
                    .help(Text(verbatim: quick.label))
                    .onHover { hoveringPrimary = $0 }
                    .accessibilityIdentifier("details-git-quick-action")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if run == nil {
                Rectangle()
                    .fill(hoveringGroup || menuOpen ? palette.border.opacity(0.65) : .clear)
                    .frame(width: 1, height: 16)
                    .accessibilityHidden(true)
                Button {
                    store.refresh(directory)
                    menuOpen = true
                } label: {
                    LucideIcon(.chevronDown)
                        .foregroundStyle(palette.mutedForeground)
                        .frame(width: 32)
                        .frame(maxHeight: .infinity)
                        .background(hoveringSecondary || menuOpen ? fill : .clear,
                                    in: UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy || !hasMenu)
                .opacity(busy || !hasMenu ? 0.64 : 1)
                .help(Text("Git action options"))
                .accessibilityLabel(Text("Git action options"))
                .accessibilityIdentifier("details-git-actions-menu")
                .onHover { hoveringSecondary = $0 }
                .frame(maxHeight: 32)
            }
        }
        .t3Font(size: 13, weight: .medium)
        .foregroundStyle(palette.detailsRowText)
        .frame(minHeight: 32)
        .background(run != nil ? (palette.isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.035))
                        : hoveringGroup || menuOpen ? fill : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .onHover { inside in
            hoveringGroup = inside
            // A menu with nothing to choose reads the status on hover instead, as T3 Code does.
            if inside && !hasMenu { store.refresh(directory) }
        }
        .t3Popup(isPresented: $menuOpen, placement: T3PopupPlacement(align: .end, matchesAnchorWidth: true)) {
            T3Menu(items: menuItems(items, canPublish: canPublish, notice: notice, error: statusError),
                   dismiss: { menuOpen = false })
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Git actions for \(context.name)"))
        .accessibilityIdentifier("details-git-actions")
    }

    private func perform(_ quick: GitQuickAction) {
        switch quick.kind {
        case .run(let action): store.run(action, context: context, model: model)
        case .pull: store.pull(context: context, model: model)
        case .publish: store.publishDialog = GitPublishRequest(context: context)
        case .hint: break
        }
    }

    private func menuItems(_ items: [GitActionMenuItem], canPublish: Bool, notice: GitActionsMenuNotice?,
                           error: String?) -> [T3MenuItem] {
        var rows = items.map { item -> T3MenuItem in
            var row = T3MenuItem.item(item.label, verbatim: true, icon: .view(AnyView(GitActionsMenuGlyph(id: item.id))),
                                      disabled: item.disabled, identifier: "details-git-action-\(item.id.rawValue)") {
                switch item.id {
                case .commit: store.openCommitDialog(context)
                case .push: store.run(.push, context: context, model: model)
                case .pullRequest: store.run(.createPullRequest, context: context, model: model)
                }
            }
            row.help = item.disabledReason(status, busy: busy)
            return row
        }
        if canPublish {
            rows.append(.item(String(localized: "Publish repository..."), verbatim: true,
                              icon: .view(AnyView(GitActionsGlyph(icon: .publish))), disabled: busy,
                              identifier: "details-git-action-publish") {
                store.publishDialog = GitPublishRequest(context: context)
            })
        }
        if let notice {
            rows.append(.custom(notice.text, disabled: true, action: {}) {
                GitActionsMenuLine(text: notice.text, tone: .warning)
            })
        }
        if let error {
            rows.append(.custom(error, disabled: true, action: {}) {
                GitActionsMenuLine(text: error, tone: .destructive)
            })
        }
        return rows
    }

    // MARK: Initialize Git

    private var initializeRow: some View {
        let _ = DiagnosticActivity.shared.count("ThreadGitActionsControl.initializeRow")
        let initializing = store.initializing.contains(context.directory)
        return Button { store.initialize(context: context, model: model) } label: {
            HStack(spacing: 10) {
                LucideIcon(.gitBranchPlus, size: 14)
                    .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(initializing ? "Initializing..." : "Initialize Git")
                    .padding(.leading, 2)
                    .lineLimit(1)
            }
        }
        .buttonStyle(ThreadDetailsRowStyle())
        .disabled(initializing)
        .accessibilityIdentifier("details-git-initialize")
    }
}

/// THREAD_DETAILS_PANEL_SPLIT_PRIMARY: 32pt (or growing for two lines), 10pt insets, the content 10pt apart.
private struct GitActionsPrimaryChrome: ViewModifier {
    let multiline: Bool

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("GitActionsPrimaryChrome.body")
        content
            .padding(.horizontal, 10)
            .padding(.vertical, multiline ? 6 : 0)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
    }
}

private struct GitActionsPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("GitActionsPressStyle.makeBody")
        configuration.label.scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// The quick action's icon and label.
private struct GitActionsQuickLabel: View {
    let action: GitQuickAction

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsQuickLabel.body")
        HStack(spacing: 10) {
            GitActionsGlyph(icon: action.icon).frame(width: 16)
            Text(verbatim: action.label)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// GitActionsControl's icons: commit, cloud upload and download, the GitHub mark for pull requests, info.
struct GitActionsGlyph: View {
    let icon: GitQuickAction.Icon
    var size: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsGlyph.body")
        Group {
            switch icon {
            case .commit: LucideIcon(.gitCommitHorizontal, size: size)
            case .push, .publish: LucideIcon(.cloudUpload, size: size)
            case .pull: LucideIcon(.cloudDownload, size: size)
            case .info: LucideIcon(.info, size: size)
            case .pullRequest:
                ProviderLogoShape(logo: .gitHub)
                    .fill(.foreground, style: FillStyle(eoFill: true))
                    .frame(width: size - 2, height: size - 2)
                    .frame(width: size, height: size)
            }
        }
        .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
        .accessibilityHidden(true)
    }
}

private struct GitActionsMenuGlyph: View {
    let id: GitActionMenuItem.ID

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsMenuGlyph.body")
        switch id {
        case .commit: GitActionsGlyph(icon: .commit)
        case .push: GitActionsGlyph(icon: .push)
        case .pullRequest: GitActionsGlyph(icon: .pullRequest)
        }
    }
}

/// The menu's warning and error lines: 12pt in the warning or destructive colour.
private struct GitActionsMenuLine: View {
    enum Tone { case warning, destructive }
    let text: String
    let tone: Tone
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsMenuLine.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Text(verbatim: text)
            .t3Font(size: 12)
            .foregroundStyle(tone == .warning ? palette.warning : palette.destructiveForeground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The running row (`GitActionProgressContent`): spinner, phase and elapsed time on one line, Git's last line
/// under the phase.
private struct GitActionsRunningContent: View {
    @ObservedObject var run: GitActionRun
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsRunningContent.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let progress = run.progress
        HStack(alignment: .top, spacing: 12) {
            GitActionsSpinner()
                .frame(width: 16, height: 18)
                .padding(.horizontal, -2)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: progress.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minHeight: 18)
                if let output = progress.output {
                    Text(verbatim: output)
                        .t3Font(size: 11)
                        .foregroundStyle(palette.mutedForeground)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(Text(verbatim: output))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            TimelineView(.periodic(from: progress.phaseStartedAt, by: 1)) { timeline in
                Text(verbatim: GitActionProgress.elapsed(since: progress.phaseStartedAt, now: timeline.date))
                    .t3Font(size: 11)
                    .monospacedDigit()
                    .foregroundStyle(palette.mutedForeground)
                    .frame(minHeight: 18)
            }
        }
        .animation(.easeOut(duration: 0.2), value: progress.output)
    }
}

/// `GitActionSuccessContent`: a 14pt check in the success colour, the title, and the description under it.
private struct GitActionsSuccessContent: View {
    let success: GitActionSuccess
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsSuccessContent.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(alignment: .top, spacing: 12) {
            LucideIcon(.circleCheck, size: 14)
                .foregroundStyle(palette.success)
                .frame(height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: success.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minHeight: 18)
                if let description = success.description {
                    Text(verbatim: description)
                        .t3Font(size: 11)
                        .foregroundStyle(palette.mutedForeground)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(Text(verbatim: description))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The 16pt spinner of the running row.
private struct GitActionsSpinner: View {
    @State private var turned = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitActionsSpinner.body")
        LucideIcon(.loaderCircle)
            .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
            .rotationEffect(.degrees(turned ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turned)
            .onAppear { turned = true }
            .accessibilityHidden(true)
    }
}
