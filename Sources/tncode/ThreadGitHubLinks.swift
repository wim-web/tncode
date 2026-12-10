import Foundation

enum ThreadPullRequestState: String, Codable {
    case open, closed, merged
}

struct ThreadPullRequestLink: Codable, Equatable, Identifiable {
    enum Source: String, Codable {
        case manual, agent, created, branch, stack

        var label: String {
            switch self {
            case .manual: String(localized: "Linked by you")
            case .agent: String(localized: "Linked by the agent")
            case .created: String(localized: "Created from this thread")
            case .branch: String(localized: "Found for the tracked branch")
            case .stack: String(localized: "Found in the stack")
            }
        }
    }

    struct StackPosition: Codable, Equatable {
        let number: Int
        let layer: Int
        let count: Int
    }

    struct AutomaticWatchRegistration: Codable, Equatable {
        let baseline: ThreadPullRequestSnapshot?
    }

    let reference: GitHubPullRequestReference
    var title: String
    var source: Source?
    var stackPosition: StackPosition?
    var linkedAt: Date?
    var registrationID: UUID?
    var pendingAutomaticWatch: AutomaticWatchRegistration?
    var snapshot: ThreadPullRequestSnapshot?

    var id: GitHubPullRequestReference { reference }

    init(reference: GitHubPullRequestReference, title: String, source: Source? = nil) {
        self.reference = reference
        self.title = title
        self.source = source
    }

    init(_ details: GitHubPullRequestDetails, source: Source? = nil, at date: Date = Date()) {
        self.init(reference: details.reference, title: details.pullRequest.title, source: source)
        linkedAt = date
        registrationID = UUID()
        snapshot = ThreadPullRequestSnapshot(details, at: date)
    }

    var canDismiss: Bool { source == .branch || source == .stack || stackPosition != nil }
}

extension GitHubPullRequestStack {
    func threadLinks() -> [ThreadPullRequestLink] {
        layers.enumerated().compactMap { index, layer in
            guard let reference = GitHubPullRequestReference(repository: reference.repository, number: layer.number) else {
                return nil
            }
            var link = ThreadPullRequestLink(reference: reference, title: layer.title ?? "#\(layer.number)", source: .stack)
            link.stackPosition = .init(number: number, layer: index + 1, count: layers.count)
            return link
        }
    }
}

struct ThreadPullRequestDiscoveryRequest: Hashable {
    struct Checkout: Hashable {
        let scope: ThreadGitHubScope
        let selectionRevision: Int
        let repositoryRevision: Int
    }

    let checkout: Checkout
    let links: [GitHubPullRequestReference]
}

struct ThreadIssueLink: Codable, Identifiable {
    enum Source: String, Codable { case manual, agent }

    let reference: GitHubIssueReference
    let title: String
    var source: Source? = nil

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
