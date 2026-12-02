import Foundation

struct ThreadPullRequestSnapshot: Codable, Equatable {
    enum State: String, Codable {
        case open, draft, closed, merged, unknown

        var isTerminal: Bool { self == .closed || self == .merged }
    }

    enum Checks: String, Codable {
        case none, pending, failed, passed, unknown
    }

    let title: String
    let state: State
    let head: String?
    let checks: Checks
    var headBranch: String?
    var baseBranch: String?
    var isDraft: Bool? { state == .unknown ? nil : state == .draft }
    var toolState: ThreadPullRequestState? {
        switch state {
        case .open, .draft: .open
        case .closed: .closed
        case .merged: .merged
        case .unknown: nil
        }
    }
    let terminalAt: Date?
    let readAt: Date

    func hasSameStatus(as other: Self) -> Bool {
        title == other.title && state == other.state && head == other.head && checks == other.checks &&
            headBranch == other.headBranch && baseBranch == other.baseBranch &&
            terminalAt == other.terminalAt
    }

    init(_ details: GitHubPullRequestDetails, at date: Date) {
        title = details.pullRequest.title
        headBranch = details.headRef
        baseBranch = details.baseRef
        readAt = date
        switch details.pullRequest.state.uppercased() {
        case "OPEN": state = details.pullRequest.isDraft ? .draft : .open
        case "CLOSED": state = .closed
        case "MERGED": state = .merged
        default: state = .unknown
        }
        terminalAt = state == .merged ? details.mergedAt : state == .closed ? details.closedAt : nil
        head = details.hasPinnedThreadHead ? details.headOID : nil
        if !details.checksAvailable || head == nil { checks = .unknown }
        else if details.checks.isEmpty { checks = .none }
        else if details.checks.contains(where: \.hasFailureLog) { checks = .failed }
        else if details.checks.contains(where: { $0.phase == .pending }) { checks = .pending }
        else if details.checks.allSatisfy({ ["SUCCESS", "NEUTRAL", "SKIPPED"].contains($0.status) }) { checks = .passed }
        else { checks = .unknown }
    }
}

enum ThreadPullRequestStatus: Equatable {
    case pending
    case unavailable
    case current(ThreadPullRequestSnapshot)
    case stale(ThreadPullRequestSnapshot)

    var snapshot: ThreadPullRequestSnapshot? {
        switch self {
        case .pending, .unavailable: nil
        case .current(let snapshot), .stale(let snapshot): snapshot
        }
    }
}

struct ThreadPullRequestPreferences: Codable, Equatable {
    static let defaults = Self()
    static let defaultInactivityDays = 7
    static let inactivityDayRange = 1...90

    var proactivePanels = false
    var settleOnMerge = false
    var inactivityDays: Int?
    var keepPullRequests = false

    var automaticSettlement: Bool { settleOnMerge || inactivityDays != nil }

    func shouldSettle(_ thread: Conversation, snapshots: [GitHubPullRequestReference: ThreadPullRequestSnapshot],
                      now: Date) -> Bool {
        let links = thread.pullRequestLinks
        let observed = links.compactMap { snapshots[$0.reference] }
        guard observed.count == links.count, observed.allSatisfy({ $0.state != .unknown }) else { return false }

        let activity = [thread.lastActiveAt, thread.sidebarAnchorAt, thread.snoozedUntil].compactMap { $0 }.max()
        if automaticSettlement, observed.allSatisfy({ $0.state.isTerminal && $0.terminalAt != nil }),
           let (link, latest) = zip(links, observed)
            .max(by: { ($0.1.terminalAt ?? .distantPast) < ($1.1.terminalAt ?? .distantPast) }),
           (latest.state == .closed || settleOnMerge),
           let terminal = latest.terminalAt, let linkedAt = link.linkedAt,
           terminal > linkedAt, terminal > (activity ?? .distantPast), terminal <= now {
            return true
        }
        guard let days = inactivityDays, Self.inactivityDayRange.contains(days),
              !keepPullRequests || links.isEmpty, let activity else { return false }
        return now.timeIntervalSince(activity) > Double(days * 86_400)
    }
}
