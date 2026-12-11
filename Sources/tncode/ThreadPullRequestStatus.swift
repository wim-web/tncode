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
    /// T3 Code's sidebarAutoSettleOnMerge, on unless turned off.
    var settleOnMerge = true
    var inactivityDays: Int?
    var keepPullRequests = false
    var watchNewLinksEnabled: Bool?

    /// Reactions that differ from each change's default, by `PullRequestWatchEvent` raw value.
    var watchReactions: [String: PullRequestWatchReaction]?

    var watchNewLinks: Bool {
        get { watchNewLinksEnabled == true }
        set { watchNewLinksEnabled = newValue ? true : nil }
    }

    func reaction(to event: PullRequestWatchEvent) -> PullRequestWatchReaction {
        guard let stored = watchReactions?[event.rawValue], event.reactions.contains(stored) else {
            return event.defaultReaction
        }
        return stored
    }

    mutating func setReaction(_ reaction: PullRequestWatchReaction, to event: PullRequestWatchEvent) {
        var stored = watchReactions ?? [:]
        stored[event.rawValue] = reaction == event.defaultReaction || !event.reactions.contains(reaction) ? nil : reaction
        watchReactions = stored.isEmpty ? nil : stored
    }

    var automaticSettlement: Bool { settleOnMerge || inactivityDays != nil }

    func shouldSettle(_ thread: Conversation, snapshots: [GitHubPullRequestReference: ThreadPullRequestSnapshot],
                      now: Date) -> Bool {
        let links = thread.pullRequestLinks
        let observed = links.compactMap { snapshots[$0.reference] }
        guard observed.count == links.count, observed.allSatisfy({ $0.state != .unknown }) else { return false }

        let activity = [thread.lastActiveAt, thread.sidebarAnchorAt, thread.snoozedUntil].compactMap { $0 }.max()
        // A pull request linked after it finished is a reference, not work the thread waited on. The branch's own
        // pull request is the thread's work however late it was found, as T3 Code settles on its branch lookup.
        if automaticSettlement, observed.allSatisfy({ $0.state.isTerminal && $0.terminalAt != nil }),
           let (link, latest) = zip(links, observed)
            .max(by: { ($0.1.terminalAt ?? .distantPast) < ($1.1.terminalAt ?? .distantPast) }),
           (latest.state == .closed || settleOnMerge),
           let terminal = latest.terminalAt,
           link.source == .branch || link.linkedAt.map({ terminal > $0 }) == true,
           terminal > (activity ?? .distantPast), terminal <= now {
            return true
        }
        guard let days = inactivityDays, Self.inactivityDayRange.contains(days),
              !keepPullRequests || links.isEmpty, let activity else { return false }
        return now.timeIntervalSince(activity) > Double(days * 86_400)
    }
}

extension ThreadPullRequestLink {
    /// Not yet merged or closed, as far as the thread last read it.
    var isOpen: Bool { snapshot.map { !$0.state.isTerminal } ?? true }
}

extension Conversation {
    /// The sidebar shows this thread's pull requests and at least one has not finished, so it keeps being read.
    var showsOpenPullRequest: Bool {
        !archived && threadShelf != .settled && isDraft != true && pullRequestLinks.contains(where: \.isOpen)
    }

    /// T3 Code's pullRequestPredatesThread: an open pull request found for the thread's branch is its own, and a
    /// merged or closed one only when it finished after the thread began (its first message, or its return from
    /// Settled), so a reused branch name does not bring in old work.
    func ownsBranchPullRequest(_ snapshot: ThreadPullRequestSnapshot) -> Bool {
        guard snapshot.state.isTerminal else { return true }
        guard let began = sidebarAnchorAt ?? lastActiveAt else { return true }
        return snapshot.terminalAt.map { $0 >= began } ?? false
    }
}
