import SwiftUI

struct ThreadPullRequestBadges: View {
    let status: ThreadPullRequestStatus
    var watching = false

    var body: some View {
        HStack(spacing: 4) {
            if let snapshot = status.snapshot, !snapshot.state.isTerminal {
                checkBadge(snapshot.checks)
            }
            if watching {
                badge(.eye, label: String(localized: "Watching pull request"))
            }
            if case .stale = status {
                badge(.clock, label: String(localized: "Last known pull request status"))
            }
        }
        .fixedSize()
    }

    var stateIcon: some View {
        let state = status.snapshot?.state
        let color: Color
        let glyph: LucideGlyph
        let label: String
        switch state {
        case .open: (glyph, color, label) = (.gitPullRequestArrow, .green, GitHubStateFilter.open.title)
        case .draft: (glyph, color, label) = (.gitPullRequestDraft, .secondary, String(localized: "Draft"))
        case .merged: (glyph, color, label) = (.gitMerge, .purple, GitHubStateFilter.merged.title)
        case .closed: (glyph, color, label) = (.gitPullRequestClosed, .red, GitHubStateFilter.closed.title)
        case .unknown: (glyph, color, label) = (.gitPullRequestArrow, .secondary, String(localized: "Unknown status"))
        case nil:
            (glyph, color, label) = status == .pending
                ? (.loaderCircle, .secondary, String(localized: "Reading pull request status…"))
                : (.gitPullRequestArrow, .secondary, String(localized: "Pull request status unavailable"))
        }
        let head = status.snapshot?.head.map { String(localized: "Head commit \(String($0.prefix(7)))") }
        return badge(glyph, label: [label, head].compactMap { $0 }.joined(separator: " · "), color: color, size: 16)
    }

    @ViewBuilder
    private func checkBadge(_ checks: ThreadPullRequestSnapshot.Checks) -> some View {
        switch checks {
        case .pending: badge(.clock, label: String(localized: "Checks pending"), color: .orange)
        case .failed: badge(.circleX, label: String(localized: "Checks failing"), color: .red)
        case .passed: badge(.circleCheck, label: String(localized: "Checks passing"), color: .green)
        case .unknown: badge(.circleDot, label: String(localized: "Check status unknown"))
        case .none: EmptyView()
        }
    }

    private func badge(_ glyph: LucideGlyph, label: String, color: Color = .secondary, size: CGFloat = 13) -> some View {
        LucideIcon(glyph, size: size)
            .foregroundStyle(color)
            .help(label)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }
}
