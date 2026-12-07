import Foundation

/// tncode's own agent tools that stop for the user's approval: the GitHub pull request and issue changes, which ask
/// unless the thread has Full access, and the scheduled task changes, which ask in every mode. T3 Code asks before
/// none of these; it only asks before a pull request push that would run the repository's push hooks.
/// Settings → Threads → Tool approvals lets each one run without asking, in every permission mode.
enum AppToolApproval: String, CaseIterable, Identifiable {
    case createPullRequest = "pull_request_create"
    case updatePullRequest = "pull_request_update"
    case reviewPullRequest = "pull_request_review"
    case respondToPullRequest = "pull_request_respond"
    case mergePullRequest = "pull_request_merge"
    case rerunChecks = "ci_rerun"
    case linkPullRequest = "link_pull_request"
    case linkPullRequests = "link_pull_requests"
    case unlinkPullRequest = "unlink_pull_request"
    case unlinkPullRequests = "unlink_pull_requests"
    case writePullRequestGuides = "write_pull_request_guides"
    case watchPullRequest = "watch_pull_request"
    case unwatchPullRequest = "unwatch_pull_request"
    case createIssue = "create_issue"
    case commentOnIssue = "comment_on_issue"
    case setIssueState = "set_issue_state"
    case linkIssue = "link_issue"
    case unlinkIssue = "unlink_issue"
    case saveScheduledTask = "schedule_task"
    case deleteScheduledTask = "delete_scheduled_task"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .createPullRequest: String(localized: "Create pull request")
        case .updatePullRequest: String(localized: "Update pull request")
        case .reviewPullRequest: String(localized: "Review pull request")
        case .respondToPullRequest: String(localized: "Comment on pull request")
        case .mergePullRequest: String(localized: "Merge pull request")
        case .rerunChecks: String(localized: "Rerun CI jobs")
        case .linkPullRequest: String(localized: "Link pull request")
        case .linkPullRequests: String(localized: "Link several pull requests")
        case .unlinkPullRequest: String(localized: "Unlink pull request")
        case .unlinkPullRequests: String(localized: "Unlink several pull requests")
        case .writePullRequestGuides: String(localized: "Write review guides")
        case .watchPullRequest: String(localized: "Watch pull request")
        case .unwatchPullRequest: String(localized: "Stop watching pull request")
        case .createIssue: String(localized: "Create issue")
        case .commentOnIssue: String(localized: "Comment on issue")
        case .setIssueState: String(localized: "Change issue state")
        case .linkIssue: String(localized: "Link issue")
        case .unlinkIssue: String(localized: "Unlink issue")
        case .saveScheduledTask: String(localized: "Save scheduled task")
        case .deleteScheduledTask: String(localized: "Delete scheduled task")
        }
    }
}
