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
        let glyph: LucideGlyph
        let color: Color
        let label: String
        if let state = status.snapshot?.state {
            (glyph, color, label) = (state.glyph, state.color, state.label)
        } else {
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

extension ThreadPullRequestSnapshot.State {
    var glyph: LucideGlyph {
        switch self {
        case .open, .unknown: .gitPullRequestArrow
        case .draft: .gitPullRequestDraft
        case .merged: .gitMerge
        case .closed: .gitPullRequestClosed
        }
    }

    var color: Color {
        switch self {
        case .open: .green
        case .draft, .unknown: .secondary
        case .merged: .purple
        case .closed: .red
        }
    }

    var label: String {
        switch self {
        case .open: GitHubStateFilter.open.title
        case .draft: String(localized: "Draft")
        case .merged: GitHubStateFilter.merged.title
        case .closed: GitHubStateFilter.closed.title
        case .unknown: String(localized: "Unknown status")
        }
    }
}

/// T3 Code's sidebar pull request badge (ThreadPullRequestBadgeControl): the number of the thread's current pull
/// request in its state's color, or, when the thread links several, how many with their overall state. tncode adds
/// the CI of the unfinished ones after it.
struct SidebarPullRequestBadge: Equatable {
    /// The current pull request, which a click opens when it is the only one.
    let reference: GitHubPullRequestReference
    /// Nil until the pull request has been read.
    let state: ThreadPullRequestSnapshot.State?
    let count: Int
    /// The unfinished pull requests' CI together, nil when none of them has CI that could be read.
    let checks: Checks?
    /// The current pull request's own state and title, then how many more the thread links.
    let label: String

    /// CI across the unfinished pull requests: failing if any fails, running if any still runs, else passing.
    /// A pull request without checks counts as passing.
    enum Checks: Equatable {
        case passed, pending, failed

        init?(_ links: [ThreadPullRequestLink]) {
            let read = links.filter(\.isOpen).compactMap(\.snapshot?.checks).filter { $0 != .unknown }
            if read.isEmpty { return nil }
            if read.contains(.failed) { self = .failed }
            else if read.contains(.pending) { self = .pending }
            else { self = .passed }
        }

        var glyph: LucideGlyph {
            switch self {
            case .passed: .circleCheck
            case .pending: .clock
            case .failed: .circleX
            }
        }

        var color: Color {
            switch self {
            case .passed: .green
            case .pending: .orange
            case .failed: .red
            }
        }

        var label: String {
            switch self {
            case .passed: String(localized: "Checks passing")
            case .pending: String(localized: "Checks pending")
            case .failed: String(localized: "Checks failing")
            }
        }
    }

    /// resolveThreadCurrentPullRequestLink: the only open pull request, the newest of several open ones, or the one
    /// that finished last. resolveThreadPullRequestBadge: all drafts, else open if any is, else merged if all are.
    init?(_ links: [ThreadPullRequestLink]) {
        let open = links.filter(\.isOpen)
        let current: ThreadPullRequestLink?
        if open.count == 1 {
            current = open.first
        } else if !open.isEmpty {
            current = open.max { ($0.linkedAt ?? .distantPast) < ($1.linkedAt ?? .distantPast) }
        } else {
            current = links.max {
                ($0.snapshot?.terminalAt ?? $0.linkedAt ?? .distantPast) < ($1.snapshot?.terminalAt ?? $1.linkedAt ?? .distantPast)
            }
        }
        guard let current else { return nil }
        reference = current.reference
        let number = reference.number
        count = links.count
        if links.count == 1 {
            state = current.snapshot?.state
        } else if links.allSatisfy({ $0.snapshot?.state == .draft }) {
            state = .draft
        } else if !open.isEmpty {
            state = .open
        } else {
            state = links.allSatisfy { $0.snapshot?.state == .merged } ? .merged : .closed
        }
        let stateLabel = current.snapshot?.state.label ?? String(localized: "Unknown status")
        let title = current.snapshot?.title ?? current.title
        let lead = String(localized: "PR #\(number) - \(stateLabel): \(title)")
        checks = Checks(links)
        let text = links.count > 1 ? String(localized: "\(lead), and \(links.count - 1) more linked") : lead
        label = [text, checks?.label].compactMap { $0 }.joined(separator: " · ")
    }

    var number: Int { reference.number }
    var text: String { count > 1 ? "+\(count)" : "\(number)" }
}
