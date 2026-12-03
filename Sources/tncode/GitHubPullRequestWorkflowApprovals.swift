import Foundation

struct GitHubWorkflowApprovalRun: Decodable, Identifiable, Sendable {
    struct Source: Decodable, Sendable {
        let fullName: String

        private enum CodingKeys: String, CodingKey { case fullName = "full_name" }
    }

    struct PullRequest: Decodable, Sendable { let number: Int }

    let id: Int
    let name: String?
    let status: String
    let conclusion: String?
    let headSHA: String
    let headBranch: String?
    let headRepository: Source?
    let pullRequests: [PullRequest]?

    private enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion
        case headSHA = "head_sha"
        case headBranch = "head_branch"
        case headRepository = "head_repository"
        case pullRequests = "pull_requests"
    }
}

extension GitHubReader {
    func pullRequestWorkflowRunsAwaitingApproval(
        on lifecycle: GitHubPullRequestLifecycle
    ) async throws -> [GitHubWorkflowApprovalRun] {
        let pr = lifecycle.pullRequest
        guard lifecycle.shouldCheckWorkflowRuns,
              let source = pr.headRepository.flatMap({ GitHubRepository(nameWithOwner: $0.nameWithOwner) }) else { return [] }
        return try await workflowRunsAwaitingApproval(
            for: lifecycle.reference, headSHA: pr.headRefOid, headBranch: pr.headRefName, source: source
        )
    }

    func pullRequestWorkflowRunsAwaitingApproval(
        on details: GitHubPullRequestDetails
    ) async throws -> [GitHubWorkflowApprovalRun] {
        guard let source = details.headRepository else { return [] }
        return try await workflowRunsAwaitingApproval(
            for: details.reference, headSHA: details.headOID, headBranch: details.headRef, source: source
        )
    }

    private func workflowRunsAwaitingApproval(
        for reference: GitHubPullRequestReference, headSHA: String, headBranch: String, source: GitHubRepository
    ) async throws -> [GitHubWorkflowApprovalRun] {
        struct Runs: Decodable {
            let totalCount: Int
            let workflowRuns: [GitHubWorkflowApprovalRun]

            enum CodingKeys: String, CodingKey {
                case totalCount = "total_count"
                case workflowRuns = "workflow_runs"
            }
        }
        guard !headSHA.isEmpty, !headBranch.isEmpty else { return [] }

        let response: Runs = try await read(
            ["api", "repos/\(reference.repository.slug)/actions/runs", "--hostname", "github.com", "--method", "GET",
             "-f", "event=pull_request", "-f", "status=action_required", "-f", "head_sha=\(headSHA)",
             "-f", "branch=\(headBranch)", "-f", "per_page=100"],
            for: .pullRequests, reportCommandFailure: true
        )
        guard response.totalCount == response.workflowRuns.count else {
            throw GitHubPullRequestActionError.unsafeWorkflowMatch
        }
        let matchingHead = response.workflowRuns.filter { run in
            run.id > 0 && (run.status == "action_required" || run.conclusion == "action_required")
                && run.headSHA == headSHA && run.headBranch == headBranch
                && run.headRepository?.fullName.lowercased() == source.slug
        }
        if source == reference.repository, matchingHead.contains(where: { ($0.pullRequests ?? []).isEmpty }) {
            throw GitHubPullRequestActionError.unsafeWorkflowMatch
        }
        let runs = matchingHead.filter { run in
            (run.pullRequests ?? []).allSatisfy { $0.number == reference.number }
        }
        guard !runs.isEmpty else { return [] }
        guard Set(runs.map(\.id)).count == runs.count,
              try await hasUniqueWorkflowHead(for: reference, headSHA: headSHA, headBranch: headBranch, source: source) else {
            throw GitHubPullRequestActionError.unsafeWorkflowMatch
        }
        return runs
    }

    func approvePullRequestWorkflows(
        _ ids: [Int], on lifecycle: GitHubPullRequestLifecycle,
        beforeWrite: (@MainActor @Sendable () throws -> Void)?
    ) async throws -> GitHubPullRequestActionResult {
        guard !ids.isEmpty, ids.count <= 100, Set(ids).count == ids.count else {
            throw GitHubPullRequestActionError.unavailable
        }
        let reference = lifecycle.reference
        var approved = 0
        do {
            for id in ids {
                let current = try await pullRequestLifecycle(for: reference)
                guard current.hasSameRevision(as: lifecycle), current.shouldCheckWorkflowRuns,
                      try await pullRequestWorkflowRunsAwaitingApproval(on: current).contains(where: { $0.id == id })
                else { throw GitHubPullRequestActionError.changed }

                try await beforeWrite?()
                _ = try await capture(
                    ["api", "repos/\(reference.repository.slug)/actions/runs/\(id)/approve",
                     "--hostname", "github.com", "--method", "POST"],
                    for: .pullRequests, reportCommandFailure: true
                )
                approved += 1
            }
        } catch {
            if approved == 0 { throw error }
            throw GitHubPullRequestActionError.workflowApprovalInterrupted(approved, error.localizedDescription)
        }
        return .workflowsApproved(approved)
    }

    private func hasUniqueWorkflowHead(
        for reference: GitHubPullRequestReference, headSHA: String, headBranch: String, source: GitHubRepository
    ) async throws -> Bool {
        struct Response: Decodable {
            struct Repository: Decodable {
                struct Connection: Decodable {
                    struct Page: Decodable { let hasNextPage: Bool }
                    struct PullRequest: Decodable {
                        struct HeadRepository: Decodable { let nameWithOwner: String }
                        let number: Int
                        let headRefOid: String
                        let headRepository: HeadRepository?
                    }
                    let pageInfo: Page
                    let nodes: [PullRequest]
                }
                let pullRequests: Connection
            }
            let repository: Repository?
        }
        let response: Response = try await pullRequestGraphQL(
            """
            query PullRequestWorkflowHeads($owner: String!, $name: String!, $branch: String!) {
              repository(owner: $owner, name: $name) {
                pullRequests(first: 100, states: [OPEN], headRefName: $branch) {
                  pageInfo { hasNextPage }
                  nodes { number headRefOid headRepository { nameWithOwner } }
                }
              }
            }
            """,
            arguments: Array(reference.graphQLArguments.dropLast(2)) + ["-f", "branch=\(headBranch)"]
        )
        guard let matches = response.repository?.pullRequests, !matches.pageInfo.hasNextPage else { return false }
        return matches.nodes.filter {
            $0.headRefOid == headSHA && $0.headRepository?.nameWithOwner.lowercased() == source.slug
        }.map(\.number) == [reference.number]
    }
}
