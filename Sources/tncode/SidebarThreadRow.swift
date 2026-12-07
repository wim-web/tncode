import SwiftUI

/// The shapes of T3 Code's sidebar rows (SidebarThreadRow.tsx and SidebarDraftBlock.tsx).
enum SidebarRowVariant: Equatable {
    /// Pinned and active threads: the project line over the title line.
    case card
    /// A thread inside a project folder: one line indented past the folder's icon.
    case folder
    /// The Snoozed shelf: one line ending in when the thread wakes.
    case snoozed(until: Date)
    /// The Settled shelf: one line, dimmed until the pointer is over it.
    case settled

    var isCard: Bool { self == .card }
}

/// What one row shows, worked out by the workspace for its label and its controls. The row draws from this
/// alone, so an evaluation of the workspace that leaves it equal does not rebuild the row.
struct SidebarRowContext: Equatable {
    let threadID: UUID
    let projectID: UUID
    let variant: SidebarRowVariant
    let selected: Bool
    let state: SidebarRowState
    let wokeAt: Date?
    let workingSince: Date?
    let unsent: Bool
    let isDraft: Bool
    let pinned: Bool
    let title: String
    /// A draft card's title: its prompt's first line, or the title it had when it opened.
    let draftTitle: String?
    let canDiscardDraft: Bool
    /// How long ago the thread was active, by the snooze clock.
    let time: String
    /// When a snoozed row wakes, by the snooze clock.
    let deadline: String?
    let projectTitle: String
    /// The name behind the project icon's monogram; the scratch project has none.
    let projectName: String?
    let projectIcon: ProjectIcon?
    let isScratch: Bool
    let provider: Provider
    /// The machine the thread runs on, at the start of the line under the title.
    let environment: SidebarEnvironment
    /// How many of the thread's terminals and of its agent's own subagents run something now.
    let runningTerminals: Int
    let runningSubagents: Int
    /// The thread's linked pull requests and issues, on the line under the title.
    let pullRequest: SidebarPullRequestBadge?
    let issues: SidebarIssueBadge?
    let canSnooze: Bool
    let operationsInProgress: Bool
    let blocksLeavingThread: Bool
    let acceptsAttachments: Bool
    /// Files dragged over the row would attach to its thread.
    let targeted: Bool
    let multilineFolders: Bool
    /// The title is the inline rename field, and whether that has focus.
    let renaming: Bool
    let renameFocused: Bool
    let draggable: Bool
    let dropPlacement: SidebarThreadPlacement?
    /// Where a dragged thread would land, while that is beside this row.
    let insertion: SidebarThreadDrag.Insertion?

    var recedes: Bool { state.recedes(isActive: selected) }
    var target: ThreadSnoozeTarget { ThreadSnoozeTarget(projectID: projectID, threadID: threadID) }
}

/// A thread's row in the sidebar, a view of its own so that SwiftUI skips it when an evaluation of the workspace
/// leaves its `SidebarRowContext` as it was. The closures and the model are for actions, which read the
/// workspace when they run; nothing the row draws comes from them.
struct SidebarThreadRow<MenuItems: View>: View, Equatable {
    let row: SidebarRowContext
    let model: WorkspaceModel
    let renameField: InlineRenameField?
    let source: SidebarThreadDrag.Source?
    let drop: SidebarThreadDrag.Destination?
    let open: () -> Void
    /// The badges' clicks: the pull request (or the Linked items list for several), the Linked items list, and the
    /// thread's terminal. Each opens the thread first.
    let openPullRequest: () -> Void
    let openLinkedItems: () -> Void
    let revealTerminal: () -> Void
    let snoozeMenu: () -> [T3MenuItem]
    let receiveDrop: ([NSPasteboardItem]) -> Bool
    let targetDrop: (Bool) -> Void
    @ViewBuilder let menuItems: () -> MenuItems
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.body")
        SidebarRowHover { hovering in
            Button(action: open) {
                rowLabel(hovering: hovering)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(T3SidebarRowBackground(selected: row.selected, targeted: row.targeted,
                                                     draft: (row.isDraft && row.variant.isCard) || row.unsent))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("thread-row-\(row.threadID)")
            .accessibilityAddTraits(row.selected ? .isSelected : [])
            .disabled(row.blocksLeavingThread && !row.selected)
            .overlay(alignment: .topTrailing) { rowControls(hovering: hovering) }
            // Working rows sit back while the status says what they're doing.
            .opacity(row.recedes && row.state.isWorking && !hovering ? 0.7 : 1)
        }
        .accessibilityElement(children: .contain)
        .contextMenu { DeferredMenuContent(content: menuItems) }
        .padding(.vertical, row.variant.isCard ? 2 : 0)
        .overlay(alignment: .topLeading) {
            if let insertion = row.insertion {
                VStack(spacing: 0) {
                    if insertion.afterRow { Spacer(minLength: 0) }
                    Rectangle().fill(palette.primary).frame(height: 2)
                    if !insertion.afterRow { Spacer(minLength: 0) }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .attachmentDropDestination(canDrop: row.acceptsAttachments || !row.blocksLeavingThread,
                                   threadSource: source, threadDrop: drop, perform: receiveDrop, isTargeted: targetDrop)
    }

    // MARK: Row label

    @ViewBuilder
    private func rowLabel(hovering: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowLabel")
        switch row.variant {
        case .card where row.isDraft:
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    draftPen
                    rowProjectIcon()
                    Text(row.projectTitle).lineLimit(1)
                        .t3Font(size: 12, weight: .medium)
                        .foregroundStyle(palette.secondaryLabel)
                    Spacer(minLength: 0)
                    if hovering { draftControls().hidden() }
                }
                .frame(height: 20)
                Text(row.draftTitle ?? row.title)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground.opacity(0.9))
                    .lineLimit(1)
                    .frame(height: 20)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(height: 78, alignment: .top)
        case .card:
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    if row.unsent { unsentPen }
                    rowProjectIcon()
                    if row.pinned { pinMark() }
                    Text(row.projectTitle).lineLimit(1)
                        .t3Font(size: 12)
                        .foregroundStyle(palette.secondaryLabel)
                    Spacer(minLength: 0)
                    cardStatusSlot(hovering: hovering)
                }
                .frame(height: 20)
                HStack(spacing: 6) {
                    rowTitle(hovering: hovering)
                    Spacer(minLength: 0)
                }
                .frame(height: 20)
                .padding(.top, 4)
                rowDetailsLine()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        case .folder where row.multilineFolders:
            VStack(alignment: .leading, spacing: 0) {
                folderTitleLine(hovering: hovering)
                    .frame(height: 24)
                rowDetailsLine()
            }
            .padding(.leading, 36)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
        case .folder:
            folderTitleLine(hovering: hovering)
                .padding(.leading, 36)
                .padding(.trailing, 10)
                .frame(height: 36)
        case .snoozed:
            HStack(spacing: 10) {
                rowProjectIcon(dimmed: !row.selected && !hovering)
                if row.unsent { unsentPen }
                rowTitle(hovering: hovering)
                Spacer(minLength: 0)
                if row.pinned { pinMark() }
                rowInlineItems()
                HStack(spacing: 4) {
                    Image(systemName: "alarm").t3Font(size: 10)
                    Text(row.deadline ?? "")
                        .monospacedDigit()
                        .accessibilityIdentifier("snooze-deadline-\(row.threadID)")
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.info)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 32, alignment: .trailing)
                .opacity(hovering ? 0 : 1)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
        case .settled:
            HStack(spacing: 10) {
                rowProjectIcon(dimmed: !hovering)
                if row.unsent { unsentPen }
                rowTitle(hovering: hovering)
                Spacer(minLength: 0)
                if row.pinned { pinMark() }
                rowInlineItems()
                rowTime()
                    .frame(minWidth: 32, alignment: .trailing)
                    .opacity(hovering ? 0 : 1)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
        }
    }

    /// A folder row's title line: the whole row, or its first line when folder rows take two.
    private func folderTitleLine(hovering: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.folderTitleLine")
        return HStack(spacing: 10) {
            if row.unsent { unsentPen }
            rowTitle(hovering: hovering)
            Spacer(minLength: 0)
            if row.pinned { pinMark() }
            if !row.multilineFolders { rowInlineItems() }
            Group {
                if let wokeAt = row.wokeAt {
                    HStack(spacing: 0) {
                        wokeButton(at: wokeAt, compact: true)
                        if hovering { settleButton(compact: true) }
                    }
                    .hidden()
                } else if let badge = row.state.badge {
                    SidebarRowStatusLabel(badge: badge, compact: true)
                        .opacity(hovering ? 0 : 1)
                } else {
                    rowTime().opacity(hovering ? 0 : 1)
                }
            }
            .frame(minWidth: 32, alignment: .trailing)
        }
    }

    /// T3 Code's line under the title in its default layout: the machine, then what still runs in the thread, its
    /// pull requests and issues, and its agent.
    private func rowDetailsLine() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowDetailsLine")
        return HStack(spacing: 6) {
            rowEnvironment()
            Spacer(minLength: 0)
            if row.runningTerminals > 0 { rowTerminalButton() }
            if row.runningSubagents > 0 { rowSubagentsBadge() }
            if let badge = row.pullRequest { rowPullRequestBadge(badge) }
            if let issues = row.issues { rowIssueBadge(issues) }
            rowProviderIcon()
        }
        .frame(height: 16)
        .padding(.top, 2)
    }

    /// A one-line row's items after the title, as T3 Code's: running terminals and linked issues.
    @ViewBuilder
    private func rowInlineItems() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowInlineItems")
        if row.runningTerminals > 0 { rowTerminalButton() }
        if let issues = row.issues { rowIssueBadge(issues) }
    }

    /// The environment item's wide form: the machine's icon and name.
    private func rowEnvironment() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowEnvironment")
        return HStack(spacing: 6) {
            EnvironmentMachineIcon(machine: row.environment.machine)
                .foregroundStyle(palette.sidebarIcon)
            Text(verbatim: row.environment.label)
                .t3Font(size: 12)
                .foregroundStyle(palette.secondaryLabel)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("thread-row-environment-\(row.threadID)")
    }

    /// ThreadTerminalStatusButton: a pulsing teal terminal that opens the thread's terminal.
    private func rowTerminalButton() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowTerminalButton")
        let label = SidebarRunningWork.terminalsLabel(row.runningTerminals)
        return Button(action: revealTerminal) {
            SidebarTerminalPulse()
                .foregroundStyle(palette.isDark ? Color(hex: 0x5EEAD4).opacity(0.9) : Color(hex: 0x0D9488))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("sidebar-terminal-status-\(row.threadID)")
    }

    /// The running subagents item: a bot and how many work.
    private func rowSubagentsBadge() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowSubagentsBadge")
        let label = SidebarRunningWork.subagentsLabel(row.runningSubagents)
        return HStack(spacing: 4) {
            LucideIcon(.bot, size: 14)
                .foregroundStyle(palette.sidebarIcon)
            Text(verbatim: "\(row.runningSubagents)")
                .t3Font(size: 12)
                .monospacedDigit()
                .foregroundStyle(palette.secondaryLabel)
        }
        .fixedSize()
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier("thread-row-subagents-\(row.threadID)")
    }

    /// ThreadPullRequestBadgeControl: the state's icon and the number (or `+count`) in the state's color.
    private func rowPullRequestBadge(_ badge: SidebarPullRequestBadge) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowPullRequestBadge")
        return SidebarLinkBadge(glyph: badge.state?.glyph ?? .gitPullRequestArrow, text: badge.text,
                         color: badge.state?.color ?? palette.secondaryLabel, label: badge.label,
                         identifier: "thread-row-pull-request-\(row.threadID)", action: openPullRequest)
    }

    /// The issue badge: the issue glyph and the number (or `+count`), muted.
    private func rowIssueBadge(_ badge: SidebarIssueBadge) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowIssueBadge")
        return SidebarLinkBadge(glyph: .circleDot, text: badge.text, color: palette.mutedForeground, label: badge.label,
                         identifier: "thread-row-issues-\(row.threadID)", action: openLinkedItems)
    }

    /// The card's status slot: the status or the time at rest; on hover it makes room for the controls drawn over
    /// it by `rowControls`.
    @ViewBuilder
    private func cardStatusSlot(hovering: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.cardStatusSlot")
        Group {
            if hovering {
                HStack(spacing: 0) {
                    if let wokeAt = row.wokeAt { wokeButton(at: wokeAt, compact: false) }
                    cardControls()
                }
                .hidden()
            } else if let wokeAt = row.wokeAt {
                wokeButton(at: wokeAt, compact: false).hidden()
            } else if let badge = row.state.badge {
                SidebarRowStatusLabel(badge: badge, workingSince: row.state.isWorking ? row.workingSince : nil)
            } else {
                rowTime()
            }
        }
        .frame(minWidth: 32, alignment: .trailing)
    }

    private func rowTitle(hovering: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowTitle")
        let recedes = row.recedes
        let color: Color
        switch row.variant {
        case .card, .folder:
            color = recedes ? palette.foreground.opacity(hovering ? 1 : 0.75)
                : row.state.status == .failed && !row.state.isUnread && !row.state.isWoke ? palette.foreground.opacity(0.95)
                : palette.foreground
        case .snoozed, .settled:
            if hovering {
                color = palette.foreground
            } else if case .settled = row.variant, !row.selected {
                color = palette.secondaryLabel
            } else {
                color = recedes ? palette.secondaryLabel
                    : row.selected || row.state.isWoke || row.state.status == .input ? palette.foreground
                    : row.state.isUnread ? palette.mutedForeground
                    : palette.secondaryLabel.opacity(0.7)
            }
        }
        return Group {
            if let renameField {
                renameField
            } else {
                Text(row.title)
                    .t3Font(size: 14, weight: recedes ? .regular : .medium)
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
        }
    }

    private func rowTime() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowTime")
        return Text(row.time)
            .t3Font(size: 12)
            .monospacedDigit()
            .foregroundStyle(palette.secondaryLabel)
            .lineLimit(1)
            .fixedSize()
    }

    private func rowProjectIcon(dimmed: Bool = false) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowProjectIcon")
        return ProjectIconView(icon: row.projectIcon, fallback: row.isScratch ? "doc" : "folder", projectName: row.projectName)
            .foregroundStyle(palette.sidebarIcon)
            .grayscale(dimmed ? 1 : 0)
            .opacity(dimmed ? 0.4 : 1)
            .accessibilityHidden(true)
    }

    /// The thread's provider, at the end of the title line as T3 Code shows it when the row has no details line.
    private func rowProviderIcon() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowProviderIcon")
        return ProviderLogoMark(provider: row.provider)
            .frame(width: 14, height: 14)
            .opacity(0.6)
            .accessibilityHidden(true)
    }

    private var penImage: some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.penImage")
        return Image(systemName: "square.and.pencil")
            .t3Font(size: 10, weight: .medium)
            .foregroundStyle(palette.warning)
            .frame(width: 12, height: 12)
    }

    private var draftPen: some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.draftPen")
        return penImage.accessibilityHidden(true)
    }

    /// A sent thread with a message typed and left unsent.
    private var unsentPen: some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.unsentPen")
        return penImage
            .help("Unsent draft")
            .accessibilityLabel("Unsent draft")
    }

    /// SidebarThreadRow's pin: a button that turns into PinOff on hover and unpins the thread.
    private func pinMark() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.pinMark")
        return SidebarPinMark {
            model.moveConversation(row.threadID, in: row.projectID, to: .active)
        }
        .disabled(row.operationsInProgress)
        .accessibilityIdentifier("unpin-thread-\(row.threadID)")
    }

    // MARK: Row controls

    /// Controls drawn over the row, outside its button: Woke, which stays, and the controls the pointer reveals.
    /// At rest the revealed controls sit invisible over the status so they keep their place for assistive apps.
    @ViewBuilder
    private func rowControls(hovering: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.rowControls")
        switch row.variant {
        case .card where row.isDraft:
            draftControls()
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .padding(.top, 8)
                .padding(.trailing, 10)
        case .card:
            HStack(spacing: 0) {
                if let wokeAt = row.wokeAt { wokeButton(at: wokeAt, compact: false) }
                // One place for the controls, so an open Snooze menu survives the pointer leaving the row.
                cardControls()
                    .frame(width: hovering ? nil : 0, alignment: .trailing)
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
            .frame(height: 20)
            .padding(.top, 8)
            .padding(.trailing, 10)
        case .folder:
            HStack(spacing: 0) {
                if let wokeAt = row.wokeAt { wokeButton(at: wokeAt, compact: true) }
                if hovering || row.wokeAt == nil {
                    settleButton(compact: true)
                        .opacity(hovering ? 1 : 0)
                        .allowsHitTesting(hovering)
                }
            }
            .frame(height: 24)
            .padding(.top, 6)
            .padding(.trailing, 10)
        case let .snoozed(until: deadline):
            Button {
                model.wakeThread(row.target, until: deadline)
            } label: {
                SidebarRowControlLabel {
                    Image(systemName: "clock.badge.xmark").t3Font(size: 10)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                }
            }
            .buttonStyle(.plain)
            .help("Wake thread now")
            .accessibilityLabel("Wake thread now")
            .accessibilityIdentifier("wake-snoozed-thread-\(row.threadID)")
            .padding(.trailing, -4)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .padding(.top, 6)
            .padding(.trailing, 10)
        case .settled:
            Button {
                model.moveConversation(row.threadID, in: row.projectID, to: .active)
            } label: {
                SidebarRowControlLabel {
                    Image(systemName: "arrow.uturn.backward").t3Font(size: 11)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                }
            }
            .buttonStyle(.plain)
            .disabled(row.operationsInProgress)
            .help("Un-settle thread")
            .accessibilityLabel("Un-settle thread")
            .accessibilityIdentifier("unsettle-thread-\(row.threadID)")
            .padding(.trailing, -4)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .padding(.top, 6)
            .padding(.trailing, 10)
        }
    }

    /// Discard draft, Snooze and Settle, as T3 Code reveals them on a card.
    private func cardControls() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.cardControls")
        return HStack(spacing: 0) {
            if row.unsent {
                Button {
                    model.discardUnsentMessage(row.threadID, in: row.projectID)
                } label: {
                    SidebarRowControlLabel {
                        Image(systemName: "xmark").t3Font(size: 11)
                            .padding(.horizontal, 6)
                            .frame(maxHeight: .infinity)
                    }
                }
                .buttonStyle(.plain)
                .help("Discard draft")
                .accessibilityLabel("Discard draft")
                .accessibilityIdentifier("discard-unsent-\(row.threadID)")
            }
            if row.canSnooze {
                // SidebarThreadRow: the presets with the time they wake at, then Custom….
                T3MenuButton(placement: T3PopupPlacement(align: .end), items: {
                    snoozeMenu()
                }) { _ in
                    SidebarRowControlLabel {
                        LucideIcon(.clock, size: 12)
                            .padding(.horizontal, 6)
                            .frame(maxHeight: .infinity)
                    }
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help("Snooze thread")
                .accessibilityLabel("Snooze thread")
                .accessibilityIdentifier("snooze-thread-row-\(row.threadID)")
            }
            settleButton(compact: false)
        }
        .frame(height: 20)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.trailing, -4)
    }

    private func settleButton(compact: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.settleButton")
        return Button {
            model.moveConversation(row.threadID, in: row.projectID, to: .settled)
        } label: {
            SidebarRowControlLabel {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark").t3Font(size: compact ? 10 : 11, weight: .medium)
                    if !compact { Text(localized: "Settle") }
                }
                .t3Font(size: 12)
                .padding(.horizontal, compact ? 8 : 6)
                .frame(maxHeight: .infinity)
            }
        }
        .buttonStyle(.plain)
        .disabled(row.operationsInProgress)
        .help("Settle thread")
        .accessibilityLabel("Settle thread")
        .accessibilityIdentifier("settle-thread-\(row.threadID)")
        .padding(.trailing, compact ? -8 : 0)
    }

    private func draftControls() -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.draftControls")
        return Button {
            model.discardDraft(row.threadID, in: row.projectID)
        } label: {
            SidebarRowControlLabel {
                Image(systemName: "xmark").t3Font(size: 10)
                    .padding(.horizontal, 4)
                    .frame(height: 20)
            }
        }
        .buttonStyle(.plain)
        .disabled(row.operationsInProgress || !row.canDiscardDraft)
        .help("Discard draft")
        .accessibilityLabel("Discard draft")
        .accessibilityIdentifier("discard-draft-row-\(row.threadID)")
    }

    private func wokeButton(at deadline: Date, compact: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarThreadRow.wokeButton")
        return Button {
            model.dismissWoke(row.target, at: deadline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: SidebarRowState.Badge.woke.symbol)
                    .t3Font(size: compact ? 10 : 13, weight: .medium)
                    .frame(width: compact ? 12 : 16, height: compact ? 12 : 16)
                Text(localized: SidebarRowState.Badge.woke.label)
            }
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(SidebarRowState.Badge.woke.color(palette))
            .fixedSize()
            .frame(height: compact ? 24 : 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Dismiss Woke notification")
        .accessibilityLabel("Dismiss Woke notification")
        .accessibilityIdentifier("dismiss-woke-\(row.threadID)")
    }
}

/// ChatHeader's rename input: 14pt medium, radius 4, an inset ring at half strength until focused.
struct InlineRenameField: View {
    @Binding var text: String
    let focus: FocusState<Bool>.Binding
    let commit: () -> Void
    let cancel: () -> Void
    /// Focus moved elsewhere while the field was open.
    let blur: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("InlineRenameField.body")
        let palette = T3Palette(colorScheme, t3Themes)
        TextField("Thread title", text: $text)
            .textFieldStyle(.plain)
            .t3Font(size: 14, weight: .medium)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(palette.ring.opacity(focus.wrappedValue ? 1 : 0.5))
                    .allowsHitTesting(false)
            }
            .focused(focus)
            .onSubmit(commit)
            .onExitCommand(perform: cancel)
            .onAppear { focus.wrappedValue = true }
            .onChange(of: focus.wrappedValue) { _, focused in
                if !focused { blur() }
            }
            .accessibilityLabel("Thread title")
            .accessibilityIdentifier("rename-title")
    }
}

private struct SidebarPinMark: View {
    let unpin: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarPinMark.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Button(action: unpin) {
            LucideIcon(hovering ? .pinOff : .pin, size: 12)
                .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground.opacity(0.65))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Unpin thread")
        .accessibilityLabel("Unpin thread")
    }
}

/// ThreadLinkBadge in an InlineButton: the glyph and the number (or `+count`) in the tone's color, the number
/// underlined under the pointer.
private struct SidebarLinkBadge: View {
    let glyph: LucideGlyph
    let text: String
    let color: Color
    let label: String
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarLinkBadge.body")
        Button(action: action) {
            HStack(spacing: 2) {
                LucideIcon(glyph, size: 12)
                Text(verbatim: text)
                    .t3Font(size: 12)
                    .monospacedDigit()
                    .underline(hovering)
                    .lineLimit(1)
            }
            .foregroundStyle(color)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}
