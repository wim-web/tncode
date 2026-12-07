import SwiftUI

/// A sidebar row's state, after T3 Code's Sidebar.logic.ts (`resolveSidebarRowStatus`, `hasUnseenCompletion`,
/// `shouldRecedeSidebarThread`) and the `topStatus` its SidebarThreadRow.tsx shows.
struct SidebarRowState: Equatable {
    enum Status: Equatable {
        case approval, input, preparing, working, waiting, failed, ready
    }

    /// What the status slot says: an icon, a word and its color.
    enum Badge: Equatable {
        case preparing, working, waiting, approval, input, failed, woke, done

        /// The English key; ja.lproj has T3 Code's Japanese.
        var label: String {
            switch self {
            case .preparing: "Setting up"
            case .working: "Working"
            case .waiting: "Waiting"
            case .approval: "Approval"
            case .input: "Input"
            case .failed: "Failed"
            case .woke: "Woke"
            case .done: "Done"
            }
        }

        /// SF Symbols for T3 Code's lucide icons: CircleDashed, CircleDotDashed, ShieldQuestion,
        /// MessageCircleQuestion, CircleAlert, AlarmClock and CircleCheck.
        var symbol: String {
            switch self {
            case .preparing, .working: "circle.dashed"
            case .waiting: "circle.dashed.inset.filled"
            case .approval: "exclamationmark.shield"
            case .input: "questionmark.bubble"
            case .failed: "exclamationmark.circle"
            case .woke: "alarm"
            case .done: "checkmark.circle"
            }
        }

        /// T3 Code's text-info-foreground, text-muted-foreground, text-warning-foreground, indigo,
        /// text-error-foreground and text-success-foreground.
        func color(_ palette: T3Palette) -> Color {
            switch self {
            case .preparing, .working: palette.info
            case .waiting: palette.mutedForeground
            case .approval, .woke: palette.warning
            case .input: palette.isDark ? Color(hex: 0xA3B3FF) : Color(hex: 0x4F39F6)
            case .failed: palette.destructiveForeground
            case .done: palette.success
            }
        }
    }

    let status: Status
    /// A turn ended with an answer the user hasn't seen yet.
    let isUnread: Bool
    /// The thread's snooze ran out and it hasn't been opened since.
    let isWoke: Bool

    /// `waiting`: no turn runs, but subagents of the thread's agent still work (T3 Code's idle runtime).
    init(turn: WorkspaceModel.BackgroundTurnStatus?, result: UnseenTurnEnd?,
         worktreeLaunch: WorktreeLaunch?, woke: Bool, waiting: Bool = false) {
        if turn == .pendingApproval {
            status = .approval
        } else if turn == .awaitingInput {
            status = .input
        } else if worktreeLaunch != nil && worktreeLaunch?.failure == nil {
            status = .preparing
        } else if turn == .working {
            status = .working
        } else if waiting {
            status = .waiting
        } else if worktreeLaunch?.failure != nil || result == .failed {
            status = .failed
        } else {
            status = .ready
        }
        isUnread = result == .done
        isWoke = woke
    }

    var isWorking: Bool { status == .preparing || status == .working }

    var badge: Badge? {
        switch status {
        case .preparing: .preparing
        case .working: .working
        case .waiting: .waiting
        case .approval: .approval
        case .input: .input
        case .failed: .failed
        case .ready: isWoke ? .woke : isUnread ? .done : nil
        }
    }

    /// Quiet rows drop to regular weight and dimmer text; the open row and anything that needs the user stay bright.
    func recedes(isActive: Bool) -> Bool {
        if isActive || status == .input { return false }
        switch status {
        case .preparing, .working, .waiting: return true
        case .ready, .approval: return !isUnread && !isWoke
        case .input, .failed: return false
        }
    }

    /// T3 Code's `formatWorkingDurationLabel`: 12s, 4m, 1h 5m.
    static func workingDuration(_ elapsed: TimeInterval) -> String {
        let seconds = elapsed.isFinite ? max(0, Int(elapsed)) : 0
        if seconds < 60 { return String(localized: "\(seconds)s") }
        let minutes = seconds / 60
        if minutes < 60 { return String(localized: "\(minutes)m") }
        return String(localized: "\(minutes / 60)h \(minutes % 60)m")
    }
}

/// The status slot's icon and word, with the working time ticking beside Working.
struct SidebarRowStatusLabel: View {
    let badge: SidebarRowState.Badge
    var workingSince: Date?
    /// Folder rows use the small icon of T3 Code's one-line rows.
    var compact = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarRowStatusLabel.body")
        HStack(spacing: 4) {
            Image(systemName: badge.symbol)
                .t3Font(size: compact ? 10 : 13, weight: .medium)
                .frame(width: compact ? 12 : 16, height: compact ? 12 : 16)
            Text(localized: badge.label)
            if let workingSince, !compact {
                TimelineView(.periodic(from: workingSince, by: 1)) { context in
                    Text(SidebarRowState.workingDuration(context.date.timeIntervalSince(workingSince)))
                        .monospacedDigit()
                }
                .accessibilityHidden(true)
            }
        }
        .t3Font(size: 12, weight: .medium)
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(badge.color(T3Palette(colorScheme, t3Themes)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("thread-status")
    }
}

/// A row control's label: muted, turning to the text color under the pointer, with no fill (T3 Code's
/// `text-muted-foreground hover:text-foreground` on a transparent button).
struct SidebarRowControlLabel<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarRowControlLabel.body")
        let palette = T3Palette(colorScheme, t3Themes)
        content
            .foregroundStyle(hovering && isEnabled ? palette.foreground : palette.mutedForeground)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

extension Conversation {
    /// Text or attachments typed into a sent thread's composer and not sent: T3 Code's unsent draft on a row.
    /// A message on its way to Pi keeps its text until Pi records it, and isn't unsent.
    var hasUnsentMessage: Bool {
        guard isDraft != true, composerSubmission == nil else { return false }
        let text = composerText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !text.isEmpty || !(composerAttachments ?? []).isEmpty
    }
}

/// A sidebar row that knows whether the pointer is over it, for the controls T3 Code swaps in on hover.
struct SidebarRowHover<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarRowHover.body")
        content(hovering).onHover { hovering = $0 }
    }
}
