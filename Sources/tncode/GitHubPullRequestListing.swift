import Foundation

struct PullRequestListEntry: Identifiable, Sendable {
    let reference: GitHubPullRequestReference
    let details: GitHubPullRequestListNode
    let viewer: String
    var reviewRequested: Bool

    var id: GitHubPullRequestReference { reference }
    var isAuthored: Bool { details.author?.login.caseInsensitiveCompare(viewer) == .orderedSame }
    var size: Int { details.additions + details.deletions }
}

struct GitHubPullRequestListNode: Decodable, Sendable {
    struct Repository: Decodable, Sendable { let nameWithOwner: String }
    struct Labels: Decodable, Sendable { let nodes: [GitHubLabel?] }
    struct Requests: Decodable, Sendable {
        struct Request: Decodable, Sendable {
            struct Reviewer: Decodable, Sendable {
                let login: String?
                let combinedSlug: String?
            }
            let requestedReviewer: Reviewer?
        }
        let nodes: [Request?]
    }
    struct Commits: Decodable, Sendable {
        struct Node: Decodable, Sendable {
            struct Commit: Decodable, Sendable {
                struct Rollup: Decodable, Sendable { let state: String }
                let statusCheckRollup: Rollup?
            }
            let commit: Commit
        }
        let nodes: [Node?]
    }

    let number: Int
    let repository: Repository
    let title: String
    let state: String
    let isDraft: Bool
    let author: GitHubAuthor?
    let labels: Labels?
    let reviewRequests: Requests?
    struct Reviews: Decodable, Sendable {
        struct Review: Decodable, Sendable {
            let state: String
            let isMinimized: Bool
        }
        let nodes: [Review?]
    }

    let reviewDecision: String?
    private let latestReviews: Reviews?
    let mergeable: String
    let commits: Commits?
    let createdAt: String
    let updatedAt: String
    let additions: Int
    let deletions: Int
    let headRefName: String
    let headRefOid: String?
    let baseRefName: String
    let viewerCanClose: Bool?

    var labelNames: [String] { labels?.nodes.compactMap { $0?.name } ?? [] }
    var reviewerNames: [String] {
        reviewRequests?.nodes.compactMap { node in
            guard let reviewer = node?.requestedReviewer else { return nil }
            if let login = reviewer.login { return login }
            return reviewer.combinedSlug
        } ?? []
    }
    var review: PullRequestReviewFilter? {
        switch reviewDecision {
        case "APPROVED": return .approved
        case "CHANGES_REQUESTED": return .changesRequested
        case "REVIEW_REQUIRED": return .required
        default:
            let states = latestReviews?.nodes.compactMap { review in
                review?.isMinimized == false ? review?.state : nil
            } ?? []
            if states.contains("CHANGES_REQUESTED") { return .changesRequested }
            if states.contains("APPROVED") { return .approved }
            return nil
        }
    }
    var checkState: String? { commits?.nodes.last.flatMap { $0 }?.commit.statusCheckRollup?.state }
    var hasConflict: Bool { state == "OPEN" && mergeable == "CONFLICTING" }
}

struct GitHubPullRequestListPage: Sendable {
    let entries: [PullRequestListEntry]
    let nextCursor: String?
}

private struct PullRequestListingResponse: Decodable {
    struct Data: Decodable {
        struct Repository: Decodable {
            let items: Connection?
            let target: GitHubPullRequestListNode?
        }
        struct Connection: Decodable {
            struct PageInfo: Decodable {
                let hasNextPage: Bool
                let endCursor: String?
            }
            let pageInfo: PageInfo
            let nodes: [GitHubPullRequestListNode?]
        }
        let viewer: GitHubAuthor
        let repository: Repository?
        let items: Connection?
    }
    let data: Data
}

extension GitHubReader {
    func pullRequestListViewer() async throws -> String {
        struct Response: Decodable {
            struct Data: Decodable { let viewer: GitHubAuthor }
            let data: Data
        }
        let response: Response = try await read(
            ["api", "graphql", "--hostname", "github.com", "--raw-field", "query=query { viewer { login } }"],
            for: .pullRequests
        )
        guard !response.data.viewer.login.isEmpty else { throw ReadError.invalidResponse(.pullRequests) }
        return response.data.viewer.login
    }

    func pullRequestList(
        _ query: PullRequestListQuery, in repository: GitHubRepository, viewer: String = "", after cursor: String? = nil,
        pageSize: Int = 50
    ) async throws -> GitHubPullRequestListPage {
        guard !query.needsViewer || !viewer.isEmpty else { throw ReadError.invalidResponse(.pullRequests) }
        let fields = """
            number title state isDraft author { login } repository { nameWithOwner }
            createdAt updatedAt additions deletions headRefName headRefOid baseRefName mergeable reviewDecision viewerCanClose
            latestReviews(first: 20) { nodes { state isMinimized } }
            labels(first: 50) { nodes { name } }
            reviewRequests(first: 30) { nodes {
                requestedReviewer { ... on User { login } ... on Team { combinedSlug } }
            } }
            commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
            """
        let pageInfo = "pageInfo { hasNextPage endCursor }"
        let document: String
        let variables: [String]
        let exact = cursor == nil && query.involvement != .reviewing ? query.exactNumber : nil
        let parts = repository.slug.split(separator: "/")
        let repositoryFields = ["--raw-field", "owner=\(parts[0])", "--raw-field", "name=\(parts[1])"]
        if let exact {
            document = """
                query($owner: String!, $name: String!, $number: Int!) {
                    viewer { login }
                    repository(owner: $owner, name: $name) {
                        target: pullRequest(number: $number) { \(fields) }
                    }
                }
                """
            variables = repositoryFields + ["--field", "number=\(exact)"]
        } else if query.searchesHost {
            document = """
                query($search: String!, $after: String) {
                    viewer { login }
                    items: search(query: $search, type: ISSUE, first: \(pageSize), after: $after) {
                        \(pageInfo)
                        nodes { ... on PullRequest { \(fields) } }
                    }
                }
                """
            variables = ["--raw-field", "search=\(query.search(in: repository, viewer: viewer))"]
        } else {
            let states = query.state == .all ? "" : "states: [\(query.state.rawValue.uppercased())], "
            document = """
                query($owner: String!, $name: String!, $after: String) {
                    viewer { login }
                    repository(owner: $owner, name: $name) {
                        items: pullRequests(first: \(pageSize), after: $after, \(states)orderBy: {field: UPDATED_AT, direction: DESC}) {
                            \(pageInfo)
                            nodes { \(fields) }
                        }
                    }
                }
                """
            variables = repositoryFields
        }
        _ = try await self.repository(matching: repository)
        let response: PullRequestListingResponse
        do {
            response = try await read(
                ["api", "graphql", "--hostname", "github.com", "--raw-field", "query=\(document)"] + variables
                    + (cursor.map { ["--raw-field", "after=\($0)"] } ?? []),
                for: .pullRequests, partialRead: .requestedReviewer
            )
        } catch ReadError.notFound where exact != nil {
            _ = try await self.repository(matching: repository)
            return .init(entries: [], nextCursor: nil)
        }
        let login = response.data.viewer.login
        guard !login.isEmpty, viewer.isEmpty || login.caseInsensitiveCompare(viewer) == .orderedSame else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        let nodes: [GitHubPullRequestListNode]
        let page = response.data.repository?.items ?? response.data.items
        if let exact, let result = response.data.repository {
            guard result.target == nil || result.target?.number == exact else { throw ReadError.invalidResponse(.pullRequests) }
            nodes = [result.target].compactMap { $0 }
        } else if let page {
            nodes = page.nodes.compactMap { $0 }
        } else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        var entries: [PullRequestListEntry] = []
        var used = Set<GitHubPullRequestReference>()
        for node in nodes {
            guard node.repository.nameWithOwner.caseInsensitiveCompare(repository.slug) == .orderedSame,
                  let reference = GitHubPullRequestReference(repository: repository, number: node.number),
                  used.insert(reference).inserted, node.additions >= 0, node.deletions >= 0,
                  node.additions <= Int.max - node.deletions,
                  ["OPEN", "MERGED", "CLOSED"].contains(node.state) else {
                throw ReadError.invalidResponse(.pullRequests)
            }
            guard query.includes(node, viewer: login, verifySearchQualifiers: exact != nil) else { continue }
            let requested = query.involvement == .reviewing
                || node.reviewerNames.contains { $0.caseInsensitiveCompare(login) == .orderedSame }
            entries.append(.init(reference: reference, details: node, viewer: login, reviewRequested: requested))
        }
        let next: String?
        if let page, page.pageInfo.hasNextPage {
            guard let end = page.pageInfo.endCursor, !end.isEmpty, !end.contains("\0"), end != cursor else {
                throw ReadError.invalidResponse(.pullRequests)
            }
            next = end
        } else {
            next = nil
        }
        if query.involvement == .all, entries.contains(where: { entry in
            !entry.isAuthored && !entry.reviewRequested && entry.details.reviewerNames.contains { $0.contains("/") }
        }) {
            let pending = (try? await reviewRequestedNumbers(query, in: repository, viewer: login)) ?? []
            for index in entries.indices where pending.contains(entries[index].reference.number) {
                entries[index].reviewRequested = true
            }
        }
        _ = try await self.repository(matching: repository)
        return .init(entries: entries, nextCursor: next)
    }

    private func reviewRequestedNumbers(
        _ query: PullRequestListQuery, in repository: GitHubRepository, viewer: String
    ) async throws -> Set<Int> {
        struct Response: Decodable {
            struct Data: Decodable {
                struct Items: Decodable {
                    struct Node: Decodable { let number: Int }
                    let nodes: [Node?]
                }
                let items: Items
            }
            let data: Data
        }
        var reviewQuery = query
        reviewQuery.involvement = .reviewing
        let document = """
            query($search: String!) {
                items: search(query: $search, type: ISSUE, first: 100) {
                    nodes { ... on PullRequest { number } }
                }
            }
            """
        let response: Response = try await read(
            ["api", "graphql", "--hostname", "github.com", "--raw-field", "query=\(document)",
             "--raw-field", "search=\(reviewQuery.search(in: repository, viewer: viewer))"],
            for: .pullRequests
        )
        return Set(response.data.items.nodes.compactMap { $0?.number })
    }
}

extension PullRequestListQuery {
    func includes(_ entry: GitHubPullRequestListNode, viewer: String, verifySearchQualifiers: Bool) -> Bool {
        let login = entry.author?.login
        if state != .all && entry.state != state.rawValue.uppercased() { return false }
        if involvement == .authored && login?.caseInsensitiveCompare(viewer) != .orderedSame { return false }
        if let author, login?.caseInsensitiveCompare(resolve(author, viewer: viewer)) != .orderedSame { return false }
        if let draft, entry.isDraft != (draft == .only) { return false }
        if let review, entry.review != (review == .none ? nil : review) { return false }
        if let checks {
            let passes = entry.checkState == "SUCCESS"
            let fails = entry.checkState == "FAILURE" || entry.checkState == "ERROR"
            if checks == .passing ? !passes : !fails { return false }
        }
        guard verifySearchQualifiers else { return true }
        let labels = Set(entry.labelNames.map { $0.lowercased() })
        guard labelGroups.allSatisfy({ group in group.contains { labels.contains($0.lowercased()) } }),
              excludedLabels.allSatisfy({ !labels.contains($0.lowercased()) }) else { return false }
        if let reviewer {
            return entry.reviewerNames.contains { $0.caseInsensitiveCompare(resolve(reviewer, viewer: viewer)) == .orderedSame }
        }
        return true
    }
}

