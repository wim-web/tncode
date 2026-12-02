import Foundation

struct GitHubPullRequestWorkflowRuns: Sendable {
    let runs: [GitHubPullRequestWorkflowRun]
    let isPartial: Bool
}

struct GitHubPullRequestWorkflowRun: Identifiable, Sendable {
    let id: Int
    let name: String
    let status: String
    let url: URL

    var phase: GitHubCheck.Phase { .init(status: status) }
}

extension GitHubReader {
    func workflowRuns(in details: GitHubPullRequestDetails) async throws -> GitHubPullRequestWorkflowRuns {
        let reference = details.reference
        let path = "repos/\(reference.repository.slug)/actions/runs"
        let response: WorkflowRunPage = try await read(
            ["api", path, "--hostname", "github.com", "--method", "GET",
             "-f", "head_sha=\(details.headOID)", "-f", "per_page=100"],
            for: .pullRequests
        )
        let knownRuns = Set(details.checks.compactMap { check -> Int? in
            guard let job = check.actionsJob, job.repository == reference.repository else { return nil }
            return job.runID
        })
        var seen = Set<Int>()
        let runs = response.workflowRuns.compactMap { run -> GitHubPullRequestWorkflowRun? in
            let subjects = run.pullRequests ?? []
            guard run.headSHA == details.headOID, run.headBranch == details.headRef,
                  subjects.contains(where: { $0.number == reference.number }) || (subjects.isEmpty && knownRuns.contains(run.id)),
                  run.id > 0, seen.insert(run.id).inserted,
                  let url = URL(string: "https://\(reference.repository.cliName)/actions/runs/\(run.id)") else { return nil }
            let status = run.status?.uppercased() ?? ""
            let conclusion = run.conclusion?.uppercased() ?? ""
            let name = run.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return GitHubPullRequestWorkflowRun(
                id: run.id, name: name.isEmpty ? String(localized: "Workflow run \(run.id)") : name,
                status: status == "COMPLETED" && !conclusion.isEmpty ? conclusion : status, url: url
            )
        }
        return GitHubPullRequestWorkflowRuns(runs: runs, isPartial: response.totalCount > response.workflowRuns.count)
    }
}

private struct WorkflowRunPage: Decodable {
    let totalCount: Int
    let workflowRuns: [WorkflowRun]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case workflowRuns = "workflow_runs"
    }

    struct WorkflowRun: Decodable {
        let id: Int
        let name: String?
        let status: String?
        let conclusion: String?
        let headSHA: String
        let headBranch: String?
        let pullRequests: [Subject]?

        enum CodingKeys: String, CodingKey {
            case id, name, status, conclusion
            case headSHA = "head_sha"
            case headBranch = "head_branch"
            case pullRequests = "pull_requests"
        }
    }

    struct Subject: Decodable {
        let number: Int
    }
}
