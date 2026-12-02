import Foundation

enum ThreadPullRequestState: String, Codable {
    case open, closed, merged
}

struct ThreadPullRequestLink: Codable, Identifiable {
    struct Snapshot: Codable, Equatable {
        let state: ThreadPullRequestState
        let headBranch: String
        let baseBranch: String
        let isDraft: Bool
    }

    let reference: GitHubPullRequestReference
    let title: String
    var snapshot: Snapshot? = nil

    init(reference: GitHubPullRequestReference, title: String) {
        self.reference = reference
        self.title = title
    }

    init(_ details: GitHubPullRequestDetails) {
        self.init(reference: details.reference, title: details.pullRequest.title)
        if let state = ThreadPullRequestState(rawValue: details.pullRequest.state.lowercased()) {
            snapshot = .init(state: state, headBranch: details.headRef, baseBranch: details.baseRef,
                             isDraft: details.pullRequest.isDraft)
        }
    }

    var id: GitHubPullRequestReference { reference }
}

struct ThreadIssueLink: Codable, Identifiable {
    let reference: GitHubIssueReference
    let title: String

    var id: GitHubIssueReference { reference }
}

struct ThreadGitHubScope: Hashable {
    let projectID: UUID
    let threadID: UUID
    let directory: String
    let canReadRepository: Bool

    init(project: Project, thread: Conversation) {
        projectID = project.id
        threadID = thread.id
        directory = thread.workingLocation.directory(in: project)
        canReadRepository = !thread.workingLocation.needsWorktree
    }
}
