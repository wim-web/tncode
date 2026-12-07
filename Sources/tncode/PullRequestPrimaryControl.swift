import SwiftUI

enum PullRequestPrimaryControl: Equatable {
    case action(GitHubPullRequestAction)
    case autoMergeEnabled(GitHubPullRequestMergeMethod)
    case resolveConflicts, merged, closed

    static func finished(_ state: String) -> Self? {
        switch state {
        case "MERGED": .merged
        case "CLOSED": .closed
        default: nil
        }
    }

    static func resolve(
        _ snapshot: GitHubPullRequestLifecycle, method: GitHubPullRequestMergeMethod?,
        stack: PullRequestStackMembership, checksPendingOrFailing: Bool
    ) -> Self? {
        let pr = snapshot.pullRequest
        if let finished = finished(pr.state) { return finished }
        guard pr.isOpen else { return nil }
        if pr.hasConflicts { return .resolveConflicts }
        if pr.isDraft { return pr.viewerCanUpdate ? .action(.ready) : nil }
        if let auto = pr.autoMergeRequest { return .autoMergeEnabled(auto.mergeMethod) }
        guard snapshot.repository.canWrite, stack != .stack else { return nil }
        if pr.isMergeQueueEnabled { return pr.isInMergeQueue ? nil : .action(.enqueue) }
        guard let method else { return nil }
        if checksPendingOrFailing, snapshot.actions.contains(.enableAutoMerge(method)) {
            return .action(.enableAutoMerge(method))
        }
        return .action(.merge(method))
    }

    var action: GitHubPullRequestAction? {
        if case .action(let action) = self { return action }
        return nil
    }

    var label: String {
        switch self {
        case .action(.merge(.merge)): String(localized: "Merge")
        case .action(.enableAutoMerge(let method)), .autoMergeEnabled(let method):
            switch method {
            case .merge: String(localized: "Auto-merge (merge)")
            case .squash: String(localized: "Auto-merge (squash and merge)")
            case .rebase: String(localized: "Auto-merge (rebase and merge)")
            }
        case .action(.ready): String(localized: "Ready for review")
        case .action(let action): action.label
        case .resolveConflicts: String(localized: "Resolve conflicts")
        case .closed: GitHubStateFilter.closed.title
        case .merged: GitHubStateFilter.merged.title
        }
    }

    var confirmationLabel: String? {
        switch self {
        case .action(.merge): String(localized: "Confirm merge?")
        case .action(.enableAutoMerge): String(localized: "Confirm auto-merge?")
        case .action(.enqueue): String(localized: "Confirm queue entry?")
        default: nil
        }
    }

    var progressLabel: String {
        switch self {
        case .action(.merge): String(localized: "Merging...")
        case .action(.enableAutoMerge): String(localized: "Enabling...")
        case .action(.enqueue): String(localized: "Queuing...")
        default: label
        }
    }

    var glyph: LucideGlyph {
        switch self {
        case .resolveConflicts: .triangleAlert
        case .closed: .gitPullRequestClosed
        case .action(.ready): .gitPullRequestArrow
        default: .gitMerge
        }
    }
}

struct PullRequestInlineConfirmation {
    private(set) var deadline: ContinuousClock.Instant?

    mutating func activate(_ control: PullRequestPrimaryControl, at now: ContinuousClock.Instant = .now) -> Bool {
        guard control.confirmationLabel != nil else { return true }
        if let deadline, now < deadline {
            cancel()
            return true
        }
        deadline = now + .seconds(3)
        return false
    }

    mutating func cancel() { deadline = nil }
}

struct PullRequestPrimaryButton: View {
    let control: PullRequestPrimaryControl
    let compact: Bool
    let writing: GitHubPullRequestAction?
    let blockedReason: String?
    let perform: () -> Void

    @State private var confirmation = PullRequestInlineConfirmation()
    @FocusState private var focused: Bool
    private var enabled: Bool { writing == nil && blockedReason == nil }
    private var armed: Bool { enabled && confirmation.deadline != nil }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestPrimaryButton.body")
        PullRequestPrimaryActionButton(control: control, compact: compact, armed: armed,
                                       writing: writing, blockedReason: blockedReason) {
            if enabled && confirmation.activate(control) { perform() }
        }
        .focused($focused)
        .background {
            if armed {
                PullRequestConfirmationDismiss { confirmation.cancel() }
                WindowKeyMonitor { event, _ in
                    let escape = event.keyCode == 53
                    guard escape || event.keyCode == 48 else { return false }
                    confirmation.cancel()
                    return escape
                }
                .frame(width: 0, height: 0)
            }
        }
        .onChange(of: focused) { if !focused { confirmation.cancel() } }
        .onChange(of: enabled) { if !enabled { confirmation.cancel() } }
        .task(id: confirmation.deadline) {
            guard let deadline = confirmation.deadline else { return }
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            if confirmation.deadline == deadline { confirmation.cancel() }
        }
    }
}

struct PullRequestPrimaryActionButton: View {
    let control: PullRequestPrimaryControl
    let compact: Bool
    let armed: Bool
    let writing: GitHubPullRequestAction?
    let blockedReason: String?
    let activate: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var label: String {
        if writing != nil, writing == control.action { return control.progressLabel }
        if armed, let label = control.confirmationLabel { return label }
        return control.label
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestPrimaryActionButton.body")
        Button(action: activate) {
            HStack(spacing: 4) {
                LucideIcon(armed ? .check : control.glyph, size: 14)
                if !compact {
                    ZStack {
                        Text(verbatim: control.label).hidden().accessibilityHidden(true)
                        Text(verbatim: label)
                    }
                    .offset(y: -0.5)
                }
            }
        }
        .buttonStyle(PullRequestPrimaryButtonStyle(compact: compact, conflict: control == .resolveConflicts,
                                                  pending: writing != nil))
        .fixedSize()
        .disabled(writing != nil || blockedReason != nil)
        .help(blockedReason ?? label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("pr-primary-action")
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: label)
    }
}

private struct PullRequestPrimaryButtonStyle: ButtonStyle {
    let compact: Bool
    let conflict: Bool
    let pending: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.t3Themes) private var themes
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestPrimaryButtonStyle.makeBody")
        let palette = T3Palette(scheme, themes)
        let shape = RoundedRectangle(cornerRadius: 8, style: .circular)
        let pressed = configuration.isPressed
        let highlighted = hovered && enabled
        let fill = conflict ? (highlighted ? palette.destructive.opacity(0.04) : palette.outlineFill)
                            : palette.primary.opacity(highlighted ? 0.90 : 1)
        let edge = conflict ? palette.outlineBorder : palette.primary
        let shadow = conflict ? Color.black.opacity(0.05) : palette.primary.opacity(0.24)
        return configuration.label
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(conflict ? palette.destructiveForeground : palette.primaryForeground)
            .padding(.leading, 6)
            .padding(.trailing, compact ? 6 : 8)
            .frame(height: 24)
            .background {
                if !pending && !pressed { shape.fill(shadow).blur(radius: 1).offset(y: 1) }
                shape.fill(fill)
                if !pending && !conflict {
                    Canvas { context, size in
                        let inner = shape.inset(by: 1).path(in: CGRect(origin: .zero, size: size))
                        context.clip(to: inner)
                        var topEdge = inner
                        topEdge.addPath(inner, transform: .init(translationX: 0, y: 1))
                        context.fill(topEdge, with: .color(pressed ? .black.opacity(0.08) : .white.opacity(0.16)),
                                     style: FillStyle(eoFill: true))
                    }
                }
                shape.strokeBorder(edge, lineWidth: 1)
            }
            .contentShape(shape)
            .compositingGroup()
            .opacity(enabled ? 1 : 0.64)
            .scaleEffect(pressed ? 0.97 : 1)
            .onHover { hovered = $0 && enabled }
    }
}

struct PullRequestPrimaryBadge: View {
    let control: PullRequestPrimaryControl
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.t3Themes) private var themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestPrimaryBadge.body")
        let palette = T3Palette(scheme, themes)
        let auto = control != .merged && control != .closed
        let shape = RoundedRectangle(cornerRadius: 8, style: .circular)
        let tone = switch control {
        case .merged: Color(hex: palette.isDark ? 0xC4B5FD : 0x7C3AED)
        case .closed: palette.destructiveForeground
        default: palette.info
        }
        HStack(spacing: 4) {
            LucideIcon(control.glyph, size: 14).opacity(0.8)
            if !compact || !auto { Text(verbatim: control.label) }
        }
        .fixedSize()
        .t3Font(size: 12, weight: .medium)
        .foregroundStyle(tone)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(auto ? palette.info.opacity(palette.isDark ? 0.16 : 0.08) : palette.outlineFill, in: shape)
        .overlay { if !auto { shape.strokeBorder(palette.outlineBorder) } }
        .help(control.label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(control.label)
    }
}

private struct PullRequestConfirmationDismiss: NSViewRepresentable {
    let cancel: () -> Void

    final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        var mouse: Any?
        var blur: NSObjectProtocol?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        DiagnosticActivity.shared.count("PullRequestConfirmationDismiss.makeNSView")
        let anchor = Anchor()
        context.coordinator.mouse = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak anchor] event in
            guard let anchor, let window = anchor.window else { return event }
            if event.window !== window || !anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) {
                cancel()
            }
            return event
        }
        context.coordinator.blur = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak anchor] notification in
            MainActor.assumeIsolated {
                if let window = anchor?.window, notification.object as? NSWindow === window { cancel() }
            }
        }
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) {
        DiagnosticActivity.shared.count("PullRequestConfirmationDismiss.updateNSView")
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("PullRequestConfirmationDismiss.dismantleNSView")
        if let mouse = coordinator.mouse { NSEvent.removeMonitor(mouse) }
        if let blur = coordinator.blur { NotificationCenter.default.removeObserver(blur) }
    }
}
