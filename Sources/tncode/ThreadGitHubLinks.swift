import Foundation

enum ThreadPullRequestState: String, Codable {
    case open, closed, merged
}

struct ThreadPullRequestLink: Codable, Equatable, Identifiable {
    let reference: GitHubPullRequestReference
    var title: String
    var linkedAt: Date?
    var registrationID: UUID?
    var snapshot: ThreadPullRequestSnapshot?

    var id: GitHubPullRequestReference { reference }

    init(reference: GitHubPullRequestReference, title: String) {
        self.reference = reference
        self.title = title
    }

    init(_ details: GitHubPullRequestDetails, at date: Date = Date()) {
        reference = details.reference
        title = details.pullRequest.title
        linkedAt = date
        registrationID = UUID()
        snapshot = ThreadPullRequestSnapshot(details, at: date)
    }
}

struct ThreadIssueLink: Codable, Identifiable {
    let reference: GitHubIssueReference
    let title: String

    var id: GitHubIssueReference { reference }
}

enum ThreadPullRequestLinkInput {
    case url(GitHubPullRequestReference)
    case number(Int)

    init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reference = GitHubPullRequestReference(url: text) {
            self = .url(reference)
        } else if let digits = text.wholeMatch(of: #/#?([0-9]+)/#)?.1, let number = Int(digits), number > 0 {
            self = .number(number)
        } else {
            return nil
        }
    }

    func reference(in checkout: GitHubRepository?) -> GitHubPullRequestReference? {
        switch self {
        case .url(let reference): return reference
        case .number(let number):
            return checkout.flatMap { GitHubPullRequestReference(repository: $0, number: number) }
        }
    }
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
