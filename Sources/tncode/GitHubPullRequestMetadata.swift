import Foundation

struct GitHubPullRequestMetadata: Sendable {
    struct Label: Decodable, Hashable, Sendable {
        let name: String
        let color: String?
    }

    enum Reviewer: Hashable, Sendable {
        case user(login: String)
        case team(slug: String)

        var name: String {
            switch self {
            case .user(let login), .team(let login): login
            }
        }
    }

    struct Review: Decodable, Sendable {
        enum Outcome: String, Decodable, Sendable {
            case approved = "APPROVED"
            case changesRequested = "CHANGES_REQUESTED"
            case commented = "COMMENTED"
            case dismissed = "DISMISSED"
            case pending = "PENDING"
        }

        let author: GitHubAuthor?
        let state: Outcome
        let isMinimized: Bool
    }

    let canEdit: Bool
    let canChangeBase: Bool
    let canLabel: Bool
    let canRequestReview: Bool
    let title: String
    let body: String
    let baseRef: String
    let author: String?
    let createdAt: Date?
    let additions: Int
    let deletions: Int
    let changedFiles: Int
    let labels: [Label]
    let reviewers: [Reviewer]
    let reviews: [Review]
}

enum GitHubPullRequestMetadataChange: Sendable {
    case title(from: String, to: String)
    case description(from: String, to: String)
    case base(from: String, to: String)
    case label(String, applied: Bool)
    case reviewer(GitHubPullRequestMetadata.Reviewer, requested: Bool)

    fileprivate func check(_ metadata: GitHubPullRequestMetadata) throws {
        let allowed: Bool
        let current: Bool
        switch self {
        case .title(let previous, _):
            allowed = metadata.canEdit
            current = metadata.title == previous
        case .description(let previous, _):
            allowed = metadata.canEdit
            current = metadata.body.utf8.elementsEqual(previous.utf8)
        case .base(let previous, _):
            allowed = metadata.canChangeBase
            current = metadata.baseRef == previous
        case .label:
            allowed = metadata.canLabel
            current = true
        case .reviewer:
            allowed = metadata.canRequestReview
            current = true
        }
        guard allowed else { throw GitHubReader.ReadError.accessDenied }
        guard current else { throw GitHubPullRequestMetadataError.changed }
    }
}

enum GitHubPullRequestMetadataError: LocalizedError {
    case changed, invalidValue, saveFailed

    var errorDescription: String? {
        switch self {
        case .changed: String(localized: "This pull request changed on GitHub. Refresh before editing it again.")
        case .invalidValue: String(localized: "Enter a valid pull request value.")
        case .saveFailed: String(localized: "GitHub could not save the pull request change.")
        }
    }
}

enum GitHubPullRequestMetadataPicker: String, Hashable, Sendable {
    case base, labels, reviewers
}

enum GitHubPullRequestMetadataCandidate: Hashable, Identifiable, Sendable {
    case branch(String)
    case label(GitHubPullRequestMetadata.Label)
    case reviewer(GitHubPullRequestMetadata.Reviewer, displayName: String?)

    var id: String {
        switch self {
        case .branch(let name): name
        case .label(let label): label.name.lowercased()
        case .reviewer(.user(let login), _): "user/\(login.lowercased())"
        case .reviewer(.team(let slug), _): "team/\(slug.lowercased())"
        }
    }

    var name: String {
        switch self {
        case .branch(let name): name
        case .label(let label): label.name
        case .reviewer(let reviewer, _): reviewer.name
        }
    }
}

struct GitHubPullRequestMetadataCandidates: Sendable {
    let values: [GitHubPullRequestMetadataCandidate]
    let hasMore: Bool
}

extension GitHubReader {
    func pullRequestMetadata(for reference: GitHubPullRequestReference) async throws -> GitHubPullRequestMetadata {
        let query = """
        query NativePullRequestMetadata($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            viewerPermission
            pullRequest(number: $number) {
              number url viewerCanUpdate title body state baseRefName author { login }
              createdAt additions deletions changedFiles
              labels(first: 100) { nodes { name color } }
              latestReviews(first: 50) { nodes { author { login } state isMinimized } }
              reviewRequests(first: 100) {
                nodes { requestedReviewer { __typename ... on User { login } ... on Bot { login } ... on Team { slug } } }
              }
            }
          }
        }
        """
        let repository: MetadataRepository = try await pullRequestMetadataQuery(query, for: reference,
                                                                               partialRead: .requestedReviewer)
        guard let item = repository.pullRequest, item.number == reference.number,
              GitHubPullRequestReference(url: item.url) == reference,
              item.additions >= 0, item.deletions >= 0, item.changedFiles >= 0 else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        let permission = repository.viewerPermission ?? ""
        let canWrite = ["WRITE", "MAINTAIN", "ADMIN"].contains(permission)
        return .init(
            canEdit: item.viewerCanUpdate, canChangeBase: item.viewerCanUpdate && item.state == "OPEN",
            canLabel: canWrite || permission == "TRIAGE",
            canRequestReview: canWrite && item.reviewRequests?.nodes.allSatisfy { $0?.requestedReviewer != nil } == true,
            title: item.title, body: item.body, baseRef: item.baseRefName, author: item.author?.login,
            createdAt: try? Date(item.createdAt, strategy: .iso8601),
            additions: item.additions, deletions: item.deletions, changedFiles: item.changedFiles,
            labels: item.labels?.nodes.compactMap { $0 } ?? [],
            reviewers: item.reviewRequests?.nodes.compactMap { $0?.requestedReviewer?.value } ?? [],
            reviews: item.latestReviews?.nodes.compactMap { $0 }.filter {
                !$0.isMinimized && $0.state != .pending && $0.state != .dismissed && $0.author != nil
            } ?? []
        )
    }

    func pullRequestMetadataCandidates(
        _ picker: GitHubPullRequestMetadataPicker, matching search: String, for reference: GitHubPullRequestReference
    ) async throws -> GitHubPullRequestMetadataCandidates {
        let selection: String
        switch picker {
        case .base:
            selection = """
            refs(refPrefix: "refs/heads/", first: 100, query: $search) { nodes { name } pageInfo { hasNextPage } }
            """
        case .labels:
            selection = """
            labels(first: 100, query: $search, orderBy: {field: NAME, direction: ASC}) {
              nodes { name color } pageInfo { hasNextPage }
            }
            """
        case .reviewers:
            selection = """
            assignableUsers(first: 100, query: $search) { nodes { login name } pageInfo { hasNextPage } }
            """
        }
        let query = """
        query NativePullRequestMetadataCandidates($owner: String!, $name: String!, $search: String) {
          repository(owner: $owner, name: $name) { \(selection) }
        }
        """
        let value = String(search.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let arguments = value.isEmpty ? [] : ["--raw-field", "search=\(value)"]
        let repository: CandidateRepository = try await pullRequestMetadataQuery(
            query, for: reference, includeNumber: false, arguments: arguments
        )
        switch picker {
        case .base:
            return try candidates(repository.refs) { .branch($0.name) }
        case .labels:
            return try candidates(repository.labels) { .label($0) }
        case .reviewers:
            return try candidates(repository.assignableUsers) { .reviewer(.user(login: $0.login), displayName: $0.name) }
        }
    }

    func changePullRequestMetadata(
        _ change: GitHubPullRequestMetadataChange, for reference: GitHubPullRequestReference
    ) async throws {
        let metadata = try await pullRequestMetadata(for: reference)
        try change.check(metadata)

        let repository = "repos/\(reference.repository.slug)"
        let pull = "\(repository)/pulls/\(reference.number)"
        let labels = "\(repository)/issues/\(reference.number)/labels"
        let method: String
        let endpoint: String
        let payload: MetadataPayload?
        switch change {
        case .title(_, let title):
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GitHubPullRequestMetadataError.invalidValue
            }
            method = "PATCH"
            endpoint = pull
            payload = .init(title: title)
        case .description(_, let body):
            method = "PATCH"
            endpoint = pull
            payload = .init(body: body)
        case .base(_, let branch):
            guard !branch.isEmpty else { throw GitHubPullRequestMetadataError.invalidValue }
            method = "PATCH"
            endpoint = pull
            payload = .init(base: branch)
        case .label(let label, let applied):
            let isApplied = metadata.labels.contains { $0.name.caseInsensitiveCompare(label) == .orderedSame }
            if applied == isApplied { return }
            method = applied ? "POST" : "DELETE"
            if applied {
                endpoint = labels
                payload = .init(labels: [label])
            } else {
                guard let component = label.addingPercentEncoding(
                    withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_~")
                ), !component.isEmpty else { throw GitHubPullRequestMetadataError.invalidValue }
                endpoint = "\(labels)/\(component)"
                payload = nil
            }
        case .reviewer(let reviewer, let requested):
            let isRequested = metadata.reviewers.contains(reviewer)
            if requested == isRequested { return }
            method = requested ? "POST" : "DELETE"
            endpoint = pull + "/requested_reviewers"
            switch reviewer {
            case .user(let login):
                payload = .init(reviewers: [login])
            case .team(let slug):
                payload = .init(reviewers: requested ? nil : [], teamReviewers: [slug])
            }
        }

        let arguments = ["api", endpoint, "--hostname", "github.com", "--method", method]
        do {
            if let payload {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let input = directory.appendingPathComponent("change.json")
                try JSONEncoder().encode(payload).write(to: input)
                _ = try await capture(arguments + ["--header", "Content-Type: application/json", "--input", input.path],
                                      for: .pullRequests)
            } else {
                _ = try await capture(arguments, for: .pullRequests)
            }
        } catch ReadError.readFailed {
            throw GitHubPullRequestMetadataError.saveFailed
        }
    }

    private func pullRequestMetadataQuery<Response: Decodable>(
        _ query: String, for reference: GitHubPullRequestReference, includeNumber: Bool = true, arguments: [String] = [],
        partialRead: GitHubPartialRead? = nil
    ) async throws -> Response {
        let parts = reference.repository.slug.split(separator: "/")
        guard parts.count == 2, reference.number <= Int32.max else { throw ReadError.invalidResponse(.pullRequests) }
        let number = includeNumber ? ["--field", "number=\(reference.number)"] : []
        let response: MetadataResponse<Response> = try await read(
            ["api", "graphql", "--hostname", "github.com", "--raw-field", "query=\(query)",
             "--raw-field", "owner=\(parts[0])", "--raw-field", "name=\(parts[1])"] + number + arguments,
            for: .pullRequests, partialRead: partialRead
        )
        guard let repository = response.data.repository else { throw ReadError.notFound(.pullRequests) }
        return repository
    }

    private func candidates<Node: Decodable>(
        _ connection: CandidateConnection<Node>?, asCandidate: (Node) -> GitHubPullRequestMetadataCandidate
    ) throws -> GitHubPullRequestMetadataCandidates {
        guard let connection else { throw ReadError.invalidResponse(.pullRequests) }
        var seen: Set<String> = []
        let values = connection.nodes.compactMap { $0 }.map(asCandidate).filter {
            !$0.name.isEmpty && seen.insert($0.id).inserted
        }
        return .init(values: values, hasMore: connection.pageInfo.hasNextPage)
    }
}

private struct MetadataPayload: Encodable {
    var title: String? = nil
    var body: String? = nil
    var base: String? = nil
    var labels: [String]? = nil
    var reviewers: [String]? = nil
    var teamReviewers: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case title, body, base, labels, reviewers
        case teamReviewers = "team_reviewers"
    }
}

private struct MetadataResponse<Repository: Decodable>: Decodable {
    struct Data: Decodable { let repository: Repository? }
    let data: Data
}

private struct MetadataRepository: Decodable {
    struct PullRequest: Decodable {
        struct Nodes<Node: Decodable>: Decodable { let nodes: [Node?] }
        struct ReviewRequest: Decodable { let requestedReviewer: GitHubMetadataReviewer? }

        let number: Int
        let url: String
        let viewerCanUpdate: Bool
        let title: String
        let body: String
        let state: String
        let baseRefName: String
        let author: GitHubAuthor?
        let createdAt: String
        let additions: Int
        let deletions: Int
        let changedFiles: Int
        let labels: Nodes<GitHubPullRequestMetadata.Label>?
        let latestReviews: Nodes<GitHubPullRequestMetadata.Review>?
        let reviewRequests: Nodes<ReviewRequest>?
    }

    let viewerPermission: String?
    let pullRequest: PullRequest?
}

private struct GitHubMetadataReviewer: Decodable {
    let __typename: String
    let login: String?
    let slug: String?

    var value: GitHubPullRequestMetadata.Reviewer? {
        switch __typename {
        case "User", "Bot": login.map { .user(login: $0) }
        case "Team": slug.map { .team(slug: $0) }
        default: nil
        }
    }
}

private struct CandidateConnection<Node: Decodable>: Decodable {
    struct PageInfo: Decodable { let hasNextPage: Bool }
    let nodes: [Node?]
    let pageInfo: PageInfo
}

private struct CandidateRepository: Decodable {
    struct Branch: Decodable { let name: String }
    struct User: Decodable {
        let login: String
        let name: String?
    }

    let refs: CandidateConnection<Branch>?
    let labels: CandidateConnection<GitHubPullRequestMetadata.Label>?
    let assignableUsers: CandidateConnection<User>?
}
