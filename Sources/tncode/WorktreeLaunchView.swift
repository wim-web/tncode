import SwiftUI

/// Where a thread's first message stands while its worktree or local thread is set up. The transcript shows the
/// message in the user's bubble right away, with this status after it, and the composer stays in place.
struct WorktreeLaunchStatus: Equatable {
    enum Kind: Equatable {
        /// Setup is under way: a progress row, and the composer's Stop cancels setup.
        case progress
        /// Setup failed at `stage`.
        case failed
        /// Setup stopped without an error: after a relaunch, or an interruption that has yet to finish.
        case paused
        /// The agent took the message, but its history does not show it.
        case unconfirmed
    }

    /// What the model allows for the open thread.
    struct Context: Equatable {
        var preparing = false
        var ready = false
        var archived = false
        var canRetry = false
        var canWorkLocally = false
        var canCancel = false
    }

    let launchID: UUID?
    let prompt: String
    let attachments: [SentAttachment]
    let kind: Kind
    let title: String
    let stage: WorktreeLaunch.Stage
    let steps: [WorktreeLaunch.Stage]
    /// Setup is being cancelled or moved to the project folder, which has no steps of its own.
    let interrupting: Bool
    let failure: String?
    let branch: String?
    let base: String?
    let path: String?
    /// The message went to the agent, which has yet to record it.
    let sent: Bool
    let canRetry: Bool
    let canWorkLocally: Bool
    let canCancel: Bool
    let canDismiss: Bool

    init(launch: WorktreeLaunch, location: ThreadLocation, projectPath: String, checkedOutBranch: String?,
         attachments: [ComposerAttachment] = [], context: Context) {
        launchID = launch.id
        prompt = launch.prompt
        self.attachments = attachments.map {
            SentAttachment(id: $0.id, name: $0.name, mimeType: $0.payload?.mimeType ?? "", hasImage: false)
        }
        stage = launch.stage
        failure = launch.failure
        interrupting = launch.interruption != nil
        sent = launch.awaitingHistory
        if let interruption = launch.interruption {
            if launch.failure != nil {
                kind = .failed
                title = String(localized: "Could not finish setup interruption")
            } else if !context.preparing {
                kind = .paused
                title = String(localized: "Setup interruption pending")
            } else {
                kind = .progress
                title = interruption == .cancel ? String(localized: "Cancelling setup…")
                    : String(localized: "Switching to local workspace…")
            }
        } else if launch.failure != nil {
            kind = .failed
            title = switch launch.stage {
            case .createCheckout: String(localized: "Couldn’t create the worktree")
            case .openThread: String(localized: "Couldn’t open the thread")
            case .sendPrompt: String(localized: "Couldn’t send the first message")
            }
        } else if launch.awaitingHistory {
            kind = context.ready ? .unconfirmed : .progress
            title = context.ready ? String(localized: "Pi could not confirm that it recorded this message.")
                : String(localized: "Waiting for Pi to confirm the first message…")
        } else if context.preparing {
            kind = .progress
            title = switch launch.stage {
            case .createCheckout: String(localized: "Creating worktree…")
            case .openThread: location == .project ? String(localized: "Opening local thread…")
                : String(localized: "Opening thread…")
            case .sendPrompt: String(localized: "Sending first message…")
            }
        } else {
            kind = .paused
            title = String(localized: "Setup paused")
        }
        steps = location == .project ? [.openThread, .sendPrompt] : [.createCheckout, .openThread, .sendPrompt]
        let checkout: (branch: String?, base: String?, path: String?) = switch location {
        case .newWorktree(let branch, let base):
            (branch, base, launch.checkout?.path ?? launch.targetPath)
        case .worktree(let path, let base):
            (launch.checkout?.branch ?? checkedOutBranch, base, path)
        case .project:
            (checkedOutBranch, nil, projectPath)
        }
        branch = checkout.branch.flatMap { $0.isEmpty ? nil : $0 }
        base = checkout.base.flatMap { $0.isEmpty ? nil : $0 }
        path = checkout.path.flatMap { $0.isEmpty ? nil : $0 }
        canRetry = context.canRetry
        canWorkLocally = context.canWorkLocally
        canCancel = context.canCancel
        canDismiss = !context.canRetry && launch.awaitingHistory && context.ready && !context.archived
    }

    /// The step `stage` is, counted from one.
    var step: Int { (steps.firstIndex(of: stage) ?? 0) + 1 }
    /// The message is waiting on setup that stopped, so the agent never got it.
    var unsent: Bool { kind == .failed || kind == .paused }
}

/// The transcript's row for setup under way, or its card once setup stopped. The row waits a moment before it shows,
/// so a quick setup never flashes, and lists the steps with the branch and folder once setup takes a while.
struct WorktreeLaunchStatusView: View {
    static let showDelay: Duration = .milliseconds(300)
    static let detailDelay: Duration = .seconds(2)

    let status: WorktreeLaunchStatus
    let retry: () -> Void
    let workLocally: () -> Void
    let cancel: () -> Void
    let dismiss: () -> Void
    @State private var shown = false
    @State private var lingering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private struct Timing: Equatable {
        let launchID: UUID?
        let progress: Bool
    }

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        Group {
            if status.kind != .progress {
                card(palette)
            } else if shown {
                progress(palette)
            }
        }
        .task(id: Timing(launchID: status.launchID, progress: status.kind == .progress)) {
            shown = false
            lingering = false
            guard status.kind == .progress else { return }
            try? await Task.sleep(for: Self.showDelay)
            guard !Task.isCancelled else { return }
            shown = true
            try? await Task.sleep(for: Self.detailDelay - Self.showDelay)
            guard !Task.isCancelled else { return }
            lingering = true
        }
    }

    private func progress(_ palette: T3Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LaunchSpinner()
                    .foregroundStyle(palette.mutedForeground)
                Text(verbatim: status.title)
                    .lineLimit(1)
                    .foregroundStyle(palette.mutedForeground)
                    .accessibilityIdentifier("worktree-launch-status")
                if !status.interrupting {
                    stepCount(palette)
                }
                Spacer(minLength: 8)
                if lingering && status.canWorkLocally {
                    workLocallyButton(.ghost)
                }
            }
            .t3Font(size: 14)
            .frame(minHeight: 28)
            if lingering {
                if !status.interrupting {
                    steps(palette)
                }
                details(palette)
                    .padding(.leading, 22)
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("worktree-launch")
    }

    private func card(_ palette: T3Palette) -> some View {
        let tint: Color? = switch status.kind {
        case .failed: palette.destructive
        case .unconfirmed: palette.warning
        case .progress, .paused: nil
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                LucideIcon(tint == nil ? .circleDashed : .triangleAlert, size: 14)
                    .foregroundStyle(tint ?? palette.mutedForeground)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                Text(verbatim: status.title)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("worktree-launch-status")
                Spacer(minLength: 8)
                stepCount(palette)
                    .t3Font(size: 12)
            }
            if let failure = status.failure {
                // The card is part of the transcript: SelectableTranscriptText says why its selectable text is not a
                // `Text`.
                SelectableTranscriptText(AttributedString(failure), color: palette.foreground, size: 12, monospaced: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.6)) }
                    .accessibilityLabel(Text(verbatim: failure))
                    .accessibilityIdentifier("worktree-launch-error")
            }
            details(palette)
            if status.canRetry || status.canDismiss || status.canWorkLocally || status.canCancel {
                HStack(spacing: 8) {
                    if status.canRetry {
                        Button(action: retry) {
                            HStack(spacing: 6) {
                                LucideIcon(.rotateCcw, size: 14)
                                Text("Retry")
                            }
                        }
                        .buttonStyle(T3ButtonStyle(kind: .primary))
                        .accessibilityIdentifier("retry-worktree")
                    } else if status.canDismiss {
                        Button("Dismiss Pending Message", action: dismiss)
                            .buttonStyle(T3ButtonStyle(kind: .outline))
                            .accessibilityIdentifier("worktree-launch-dismiss")
                    }
                    if status.canWorkLocally {
                        workLocallyButton(.outline)
                    }
                    Spacer(minLength: 8)
                    if status.canCancel {
                        Button("Return to Draft", action: cancel)
                            .buttonStyle(T3ButtonStyle(kind: .ghost))
                            .help("Cancel setup and return to draft")
                            .accessibilityIdentifier("worktree-launch-cancel")
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(palette.card)
                .overlay { RoundedRectangle(cornerRadius: 12).fill((tint ?? .clear).opacity(0.06)) }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(tint.map { $0.opacity(0.3) } ?? palette.border.opacity(0.6))
        }
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("worktree-launch")
    }

    private func stepCount(_ palette: T3Palette) -> some View {
        Text("Step \(status.step) of \(status.steps.count)")
            .monospacedDigit()
            .foregroundStyle(palette.mutedForeground.opacity(0.7))
            .fixedSize()
            .accessibilityValue(Text(verbatim: status.stage.label))
            .accessibilityIdentifier("worktree-launch-stage")
    }

    /// The steps on a line down the left, the current one marked.
    private func steps(_ palette: T3Palette) -> some View {
        let current = status.step - 1
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(status.steps.enumerated()), id: \.offset) { index, stage in
                HStack(spacing: 8) {
                    StepDot(done: index < current, current: index == current, palette: palette)
                    Text(verbatim: stage.label)
                        .foregroundStyle(index == current ? palette.foreground
                                         : palette.mutedForeground.opacity(index < current ? 1 : 0.7))
                }
                .frame(minHeight: 20)
            }
        }
        .t3Font(size: 13)
        .padding(.leading, 14)
        .overlay(alignment: .leading) { Rectangle().fill(palette.border).frame(width: 1) }
        .padding(.leading, 6)
    }

    /// The branch and the base it starts from, and the folder the thread works in.
    private func details(_ palette: T3Palette) -> some View {
        let branch = status.branch.map { branch in
            HStack(spacing: 5) {
                LucideIcon(.gitBranch, size: 12)
                Text(verbatim: branch)
                    .lineLimit(1)
                    .accessibilityIdentifier("worktree-launch-branch")
                if let base = status.base {
                    Text(verbatim: "←").accessibilityHidden(true)
                    Text(verbatim: base)
                        .lineLimit(1)
                        .accessibilityIdentifier("worktree-launch-base")
                }
            }
            .help(status.base.map { "\(branch) ← \($0)" } ?? branch)
        }
        let folder = status.path.map { path in
            HStack(spacing: 5) {
                LucideIcon(.folder, size: 12)
                Text(verbatim: path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("worktree-launch-path")
            }
            .help(path)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                branch
                folder
            }
            VStack(alignment: .leading, spacing: 4) {
                branch
                folder
            }
        }
        .t3Font(size: 12, design: .monospaced)
        .foregroundStyle(palette.mutedForeground)
    }

    private func workLocallyButton(_ kind: T3ButtonStyle.Kind) -> some View {
        Button(action: workLocally) {
            HStack(spacing: 6) {
                LucideIcon(.laptop, size: 14)
                Text("Work locally")
            }
        }
        .buttonStyle(T3ButtonStyle(kind: kind, height: kind == .ghost ? 24 : 28))
        .accessibilityIdentifier("worktree-launch-work-locally")
    }
}

private struct StepDot: View {
    let done: Bool
    let current: Bool
    let palette: T3Palette

    var body: some View {
        ZStack {
            if current {
                Circle().fill(palette.info.opacity(0.22)).frame(width: 13, height: 13)
                Circle().fill(palette.info).frame(width: 7, height: 7)
            } else if done {
                Circle().fill(palette.success).frame(width: 7, height: 7)
            } else {
                Circle().strokeBorder(palette.mutedForeground.opacity(0.6)).frame(width: 7, height: 7)
            }
        }
        .frame(width: 13, height: 13)
        .accessibilityHidden(true)
    }
}

private struct LaunchSpinner: View {
    @State private var turned = false

    var body: some View {
        LucideIcon(.loaderCircle, size: 14)
            .rotationEffect(.degrees(turned ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turned)
            .onAppear { turned = true }
            .accessibilityHidden(true)
    }
}
