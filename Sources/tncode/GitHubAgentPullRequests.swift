import Foundation

enum PullRequestTool: String, Decodable {
    case list = "pull_request_list"
    case read = "pull_request_read"
    case create = "pull_request_create"
    case update = "pull_request_update"
    case review = "pull_request_review"
    case respond = "pull_request_respond"
    case merge = "pull_request_merge"
    case logs = "ci_logs"
    case rerun = "ci_rerun"
    case link = "link_pull_request"
    case unlink = "unlink_pull_request"
    case listLinks = "list_thread_pull_requests"
    case watch = "watch_pull_request"
    case unwatch = "unwatch_pull_request"

    var needsApproval: Bool {
        switch self {
        case .list, .read, .logs, .listLinks: false
        default: true
        }
    }
}

struct PullRequestToolRequest: Decodable {
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    let name: PullRequestTool
    let argumentsJSON: String

    func arguments() throws -> PullRequestToolArguments {
        guard argumentsJSON.utf8.count <= 1024 * 1024, !argumentsJSON.contains("\\u0000") else {
            throw WorkspaceError("Invalid pull request arguments.")
        }
        return try JSONDecoder().decode(PullRequestToolArguments.self, from: Data(argumentsJSON.utf8))
    }
}

struct PullRequestToolCancellation: Decodable {
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
}

struct PullRequestToolResult: Encodable {
    let type = "pullRequestToolResult"
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    let resultJSON: String?
    let error: String?
}

struct PullRequestToolArguments: Decodable {
    struct LineComment: Decodable {
        let path: String
        let line: Int
        let startLine: Int?
        let side: String?
        let body: String
    }

    let url: String?
    let number: Int?
    let title: String?
    let body: String?
    let base: String?
    let draft: Bool?
    let page: Int?
    let limit: Int?
    let state: String?
    let include: [String]?
    let ready: Bool?
    let addLabels: [String]?
    let removeLabels: [String]?
    let requestReviewers: [String]?
    let verdict: String?
    let expectedHeadSha: String?
    let comments: [LineComment]?
    let method: String?
    let auto: Bool?
    let reviewThreadId: String?
    let resolved: Bool?
    let check: String?
    let tailLines: Int?
    let until: PullRequestWatchUntil?
}

struct GitHubAgentPullRequests {
    typealias BeforeWrite = @MainActor () throws -> Void
    let reader: GitHubReader
    let repository: GitHubRepository

    var repoEndpoint: String { "repos/\(repository.slug)" }
    var repoFlag: [String] { ["--repo", repository.cliName] }

    func reference(for input: PullRequestToolArguments) async throws -> GitHubPullRequestReference {
        if let url = input.url {
            guard let reference = GitHubPullRequestReference(url: url), reference.repository == repository,
                  input.number == nil || input.number == reference.number else {
                throw WorkspaceError("Use a pull request URL or number in \(repository.slug).")
            }
            return reference
        }
        if let number = input.number {
            guard let reference = GitHubPullRequestReference(repository: repository, number: number) else {
                throw WorkspaceError("Enter a positive pull request number.")
            }
            return reference
        }
        let branch = try await currentBranch()
        guard let reference = try await branchPullRequest(branch) else {
            throw WorkspaceError("This checkout's branch has no open pull request in \(repository.slug).")
        }
        return reference
    }

    private func currentBranch() async throws -> String {
        guard let branch = try await GitWorkspace(path: reader.directory).currentBranch(),
              !branch.isEmpty else { throw WorkspaceError("Check out a named Git branch first.") }
        return branch
    }

    private func branchPullRequest(_ branch: String) async throws -> GitHubPullRequestReference? {
        let owner = String(repository.slug.split(separator: "/")[0])
        let items = try await objects(path: repoEndpoint + "/pulls", parameters: ["state": "open", "head": "\(owner):\(branch)"])
        guard items.count <= 1 else { throw WorkspaceError("This branch has multiple open pull requests. Specify one by number.") }
        return try items.first.map(identity)
    }

    func list(_ input: PullRequestToolArguments) async throws -> [String: Any] {
        let state = input.state ?? "open"
        guard ["open", "closed", "merged", "all"].contains(state) else {
            throw WorkspaceError("Invalid pull request state.")
        }
        let page = max(1, input.page ?? 1)
        let count = max(1, min(input.limit ?? 30, 100))
        let items = try await objects(path: repoEndpoint + "/pulls", parameters: [
            "state": state == "merged" ? "closed" : state, "sort": "updated", "direction": "desc",
            "page": String(page), "per_page": String(count),
        ])
        var result: [[String: Any]] = []
        for item in items {
            let reference = try identity(item)
            var reported = item["state"] as? String ?? ""
            if !(item["merged_at"] is NSNull), item["merged_at"] != nil { reported = "merged" }
            if state == "merged", reported != "merged" { continue }
            if state == "closed", reported == "merged" { continue }
            result.append(["number": reference.number, "url": reference.url.absoluteString,
                           "title": item["title"] as? String ?? "", "state": reported,
                           "draft": item["draft"] as? Bool ?? false, "updatedAt": item["updated_at"] ?? NSNull()])
        }
        return ["repository": repository.slug, "items": result, "nextPage": items.count == count ? page + 1 as Any : NSNull()]
    }

    func read(_ reference: GitHubPullRequestReference, input: PullRequestToolArguments) async throws -> [String: Any] {
        let details = try await reader.linkedPullRequestDetails(for: reference, includeMergeability: true)
        var result = representation(details)
        for section in Set(input.include ?? []) {
            switch section {
            case "body", "checks":
                break
            case "diff":
                let output = try await reader.capture(
                    ["pr", "diff", String(reference.number)] + repoFlag, for: .pullRequests, outputLimit: 128 * 1024
                )
                guard try await reader.linkedPullRequestDetails(for: reference).headOID == details.headOID else {
                    throw Self.headChanged
                }
                result[section] = String(decoding: output.bytes, as: UTF8.self)
                result["diffTruncated"] = output.truncated
            case "comments":
                result[section] = try await objects(path: "\(repoEndpoint)/issues/\(reference.number)/comments")
            case "reviews":
                result[section] = try await objects(path: endpoint(reference) + "/reviews")
            case "threads":
                result[section] = try await reviewThreads(reference)
            case "files", "commits":
                result[section] = try await objects(path: endpoint(reference) + "/" + section)
            default:
                throw WorkspaceError("Unknown pull request read section.")
            }
        }
        return result
    }

    func representation(_ details: GitHubPullRequestDetails) -> [String: Any] {
        [
            "number": details.reference.number, "url": details.url.absoluteString, "repository": repository.slug,
            "title": details.pullRequest.title, "body": details.body, "state": details.pullRequest.state.lowercased(),
            "draft": details.pullRequest.isDraft, "headSha": details.headOID, "head": details.headRef,
            "base": details.baseRef, "mergeability": details.mergeability ?? "UNKNOWN",
            "checks": details.checks.map { check in
                ["name": check.name, "status": check.status, "workflow": check.workflowName as Any? ?? NSNull(),
                 "url": check.url?.absoluteString as Any? ?? NSNull()]
            },
        ]
    }

    struct CreateTarget {
        let branch: String
        let head: String
        let base: String
        let remote: String
    }

    func createTarget(_ input: PullRequestToolArguments) async throws -> CreateTarget {
        let branch = try await currentBranch()
        let git = GitWorkspace(path: reader.directory)
        guard let head = try await git.headObjectID(), Self.validSHA(head) else {
            throw WorkspaceError("Commit to the branch before creating a pull request.")
        }
        let base: String
        if let explicit = input.base {
            base = explicit
        } else {
            struct Repo: Decodable { struct Branch: Decodable { let name: String }; let defaultBranchRef: Branch }
            let repo: Repo = try await reader.read(["repo", "view", repository.cliName, "--json", "defaultBranchRef"], for: .pullRequests)
            base = repo.defaultBranchRef.name
        }
        guard branch != base, !base.isEmpty else { throw WorkspaceError("Select a base branch different from the checkout's branch.") }
        let remotes = try await git.fetchRemotes().filter { remote in
            GitHubRepository.remotePath(remote.url, hosts: ["github.com"]).flatMap(GitHubRepository.init(remotePath:)) == repository
        }
        guard let remote = remotes.first(where: { $0.name == "origin" }) ?? remotes.first else {
            throw GitHubReader.ReadError.repositoryChanged
        }
        return CreateTarget(branch: branch, head: head, base: base, remote: remote.name)
    }

    func create(_ input: PullRequestToolArguments, target: CreateTarget, beforeWrite: @escaping BeforeWrite)
        async throws -> (GitHubPullRequestDetails, created: Bool) {
        guard let title = input.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let body = input.body else { throw WorkspaceError("The pull request needs a title and body.") }
        _ = try await reader.repository(matching: repository)
        let git = GitWorkspace(path: reader.directory)
        guard try await currentBranch() == target.branch, try await git.headObjectID() == target.head else {
            throw WorkspaceError("The checkout changed. Reconfirm the pull request.")
        }
        if let existing = try await branchPullRequest(target.branch) {
            return (try await reader.linkedPullRequestDetails(for: existing), false)
        }
        let pushURLs = try await git.run(["remote", "get-url", "--push", "--all", "--", target.remote], outputLimit: 32 * 1024)
        let urls = String(decoding: pushURLs.output.bytes, as: UTF8.self).split(separator: "\n")
        guard !pushURLs.output.truncated, urls.count == 1,
              GitHubRepository.remotePath(String(urls[0]), hosts: ["github.com"])
                .flatMap(GitHubRepository.init(remotePath:)) == repository else {
            throw WorkspaceError("The configured push remote does not point to \(repository.slug).")
        }
        try await beforeWrite()
        _ = try await git.run(
            ["push", "--no-follow-tags", "--recurse-submodules=no", "--", target.remote,
             "\(target.head):refs/heads/\(target.branch)"], outputLimit: 64 * 1024
        )
        let values: [String: Any] = ["title": title, "body": body, "base": target.base,
                                     "head": target.branch, "draft": input.draft == true]
        let output: [String: Any]
        do {
            output = try object(try await apiPost(path: repoEndpoint + "/pulls", values: values, beforeWrite: beforeWrite))
        } catch {
            try Task.checkCancellation()
            if let existing = try? await branchPullRequest(target.branch) {
                return (try await reader.linkedPullRequestDetails(for: existing), false)
            }
            throw error
        }
        let reference = try identity(output)
        return (try await reader.linkedPullRequestDetails(for: reference), true)
    }

    func mutate(_ tool: PullRequestTool, reference: GitHubPullRequestReference,
                input: PullRequestToolArguments, beforeWrite: @escaping BeforeWrite) async throws -> [String: Any] {
        let details = try await reader.linkedPullRequestDetails(for: reference)
        switch tool {
        case .update:
            try await update(details, input: input, beforeWrite: beforeWrite)
        case .review:
            try await review(details, input: input, beforeWrite: beforeWrite)
        case .respond:
            try await respond(reference, input: input, beforeWrite: beforeWrite)
        case .merge:
            guard let sha = input.expectedHeadSha, Self.validSHA(sha), sha == details.headOID else { throw Self.headChanged }
            let method = input.method ?? "squash"
            guard ["squash", "merge", "rebase"].contains(method) else { throw WorkspaceError("Invalid merge method.") }
            var flags = ["--" + method, "--match-head-commit", sha]
            if input.auto == true { flags.append("--auto") }
            try await command("merge", reference, flags, beforeWrite: beforeWrite)
        default:
            throw WorkspaceError("Unknown pull request write.")
        }
        return representation(try await reader.linkedPullRequestDetails(for: reference, includeMergeability: true))
    }

    private func update(_ details: GitHubPullRequestDetails, input: PullRequestToolArguments,
                        beforeWrite: @escaping BeforeWrite) async throws {
        let reference = details.reference
        var flags: [String] = []
        if let title = input.title, title != details.pullRequest.title { flags.append("--title=" + title) }
        if let body = input.body, body != details.body { flags.append("--body=" + body) }
        for (flag, names) in [("add-label", input.addLabels), ("remove-label", input.removeLabels), ("add-reviewer", input.requestReviewers)] {
            for name in names ?? [] { flags.append("--\(flag)=\(name)") }
        }
        guard input.state == nil || ["open", "closed"].contains(input.state ?? ""),
              !flags.isEmpty || input.title != nil || input.body != nil || input.ready != nil || input.state != nil else {
            throw WorkspaceError("Specify the pull request fields to update.")
        }
        if input.state == "open", details.pullRequest.state == "CLOSED" {
            try await command("reopen", reference, [], beforeWrite: beforeWrite)
        }
        if !flags.isEmpty { try await command("edit", reference, flags, beforeWrite: beforeWrite) }
        if let ready = input.ready, ready == details.pullRequest.isDraft {
            try await command("ready", reference, ready ? [] : ["--undo"], beforeWrite: beforeWrite)
        }
        if input.state == "closed", details.pullRequest.state == "OPEN" {
            try await command("close", reference, [], beforeWrite: beforeWrite)
        }
    }

    private func review(_ details: GitHubPullRequestDetails, input: PullRequestToolArguments,
                        beforeWrite: @escaping BeforeWrite) async throws {
        let reference = details.reference
        let events = ["approve": "APPROVE", "request-changes": "REQUEST_CHANGES", "comment": "COMMENT"]
        guard let verdict = input.verdict, let event = events[verdict] else { throw WorkspaceError("Invalid review verdict.") }
        if verdict == "approve" || input.expectedHeadSha != nil {
            guard let sha = input.expectedHeadSha, Self.validSHA(sha), sha == details.headOID else { throw Self.headChanged }
        }
        guard !details.headOID.isEmpty else { throw Self.headChanged }
        let comments: [[String: Any]] = try (input.comments ?? []).map { comment in
            guard comment.line > 0, !comment.path.isEmpty, !comment.body.isEmpty,
                  comment.side == nil || ["old", "new"].contains(comment.side ?? ""),
                  comment.startLine == nil || (1..<comment.line).contains(comment.startLine ?? 0) else {
                throw WorkspaceError("Invalid inline review comment.")
            }
            let side = comment.side == "old" ? "LEFT" : "RIGHT"
            var values: [String: Any] = ["path": comment.path, "line": comment.line, "side": side, "body": comment.body]
            if let start = comment.startLine {
                values["startLine"] = start
                values["startSide"] = side
            }
            return values
        }
        // Bind the review to the commit and resolve the PR node via the repository-scoped API.
        let pr = try object(try await api(path: endpoint(reference)))
        guard try identity(pr) == reference, let node = pr["node_id"] as? String else { throw Self.invalidResponse }
        guard let head = pr["head"] as? [String: Any], head["sha"] as? String == details.headOID else { throw Self.headChanged }
        var values: [String: Any] = ["pullRequestId": node, "commitOID": details.headOID, "event": event]
        values["body"] = input.body
        if !comments.isEmpty { values["threads"] = comments }
        let query = "mutation($input:AddPullRequestReviewInput!) { addPullRequestReview(input:$input) { pullRequestReview { id } } }"
        _ = try await graph(query, variables: ["input": values], beforeWrite: beforeWrite)
    }

    private func respond(_ reference: GitHubPullRequestReference, input: PullRequestToolArguments,
                         beforeWrite: @escaping BeforeWrite) async throws {
        let body = input.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body?.isEmpty == false || input.resolved != nil else { throw WorkspaceError("Provide a reply or resolution.") }
        if let threadID = input.reviewThreadId {
            guard try await reviewThreads(reference).contains(where: { $0["id"] as? String == threadID }) else {
                throw WorkspaceError("That review thread does not belong to this pull request.")
            }
            if let body, !body.isEmpty {
                let query = "mutation($input:AddPullRequestReviewThreadReplyInput!) { addPullRequestReviewThreadReply(input:$input) { comment { id } } }"
                _ = try await graph(query, variables: ["input": ["pullRequestReviewThreadId": threadID, "body": body]], beforeWrite: beforeWrite)
            }
            if let resolved = input.resolved {
                let mutation = resolved ? "resolveReviewThread" : "unresolveReviewThread"
                let type = resolved ? "ResolveReviewThreadInput" : "UnresolveReviewThreadInput"
                let query = "mutation($input:\(type)!) { \(mutation)(input:$input) { thread { id } } }"
                _ = try await graph(query, variables: ["input": ["threadId": threadID]], beforeWrite: beforeWrite)
            }
        } else {
            guard let body, !body.isEmpty, input.resolved == nil else { throw WorkspaceError("Provide a pull request comment or review thread ID.") }
            _ = try await apiPost(path: "\(repoEndpoint)/issues/\(reference.number)/comments", values: ["body": body], beforeWrite: beforeWrite)
        }
    }

    func checks(_ reference: GitHubPullRequestReference, input: PullRequestToolArguments,
                beforeRerun: BeforeWrite? = nil) async throws -> [String: Any] {
        let details = try await reader.linkedPullRequestDetails(for: reference)
        let checks = details.checks.filter { check in
            input.check.map { check.name == $0 } ?? check.hasFailureLog
        }
        var results: [[String: Any]] = []
        var visitedRuns = Set<Int>()
        for check in checks {
            var result: [String: Any] = ["name": check.name, "url": check.url?.absoluteString as Any? ?? NSNull()]
            do {
                if let beforeRerun {
                    guard let job = check.actionsJob, job.repository == repository else { throw GitHubCheckLogError.unsupported }
                    let path = "\(repoEndpoint)/actions/jobs/\(job.jobID)"
                    let info = try object(try await api(path: path))
                    guard info["id"] as? Int == job.jobID, info["run_id"] as? Int == job.runID,
                          info["head_sha"] as? String == details.headOID,
                          try await reader.linkedPullRequestDetails(for: reference).headOID == details.headOID else {
                        throw Self.headChanged
                    }
                    if input.check != nil {
                        _ = try await apiPost(path: path + "/rerun", values: [:], beforeWrite: beforeRerun)
                    } else if !visitedRuns.contains(job.runID) {
                        _ = try await apiPost(path: "\(repoEndpoint)/actions/runs/\(job.runID)/rerun-failed-jobs", values: [:], beforeWrite: beforeRerun)
                        visitedRuns.insert(job.runID)
                    }
                    result["rerun"] = true
                } else {
                    let log = try await reader.checkLog(for: check, in: details, allowSuccessful: input.check != nil,
                                                       lineLimit: max(1, min(2000, input.tailLines ?? 200)))
                    result["log"] = log.text
                    result["truncated"] = log.truncated
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result["detail"] = error.localizedDescription
                if beforeRerun != nil { result["rerun"] = false }
            }
            results.append(result)
        }
        return ["number": reference.number, "url": reference.url.absoluteString, "checks": results]
    }

    private func reviewThreads(_ reference: GitHubPullRequestReference) async throws -> [[String: Any]] {
        let parts = repository.slug.split(separator: "/").map(String.init)
        let query = """
        query($owner:String!, $name:String!, $number:Int!, $cursor:String) {
          repository(owner:$owner, name:$name) {
            pullRequest(number:$number) {
              url
              reviewThreads(first:30, after:$cursor) {
                pageInfo { hasNextPage endCursor }
                nodes {
                  id isResolved isOutdated path line
                  comments(first:10) { totalCount nodes { id body url author { login } } }
                }
              }
            }
          }
        }
        """
        var variables: [String: Any] = ["owner": parts[0], "name": parts[1], "number": reference.number]
        var threads: [[String: Any]] = []
        var seen = Set<String>()
        while true {
            let data = try await graph(query, variables: variables)
            guard let repo = data["repository"] as? [String: Any], let pr = repo["pullRequest"] as? [String: Any],
                  let url = pr["url"] as? String, GitHubPullRequestReference(url: url) == reference,
                  let connection = pr["reviewThreads"] as? [String: Any],
                  let nodes = connection["nodes"] as? [[String: Any]],
                  let page = connection["pageInfo"] as? [String: Any] else { throw Self.invalidResponse }
            threads += nodes
            guard page["hasNextPage"] as? Bool == true else { return threads }
            guard let cursor = page["endCursor"] as? String, seen.insert(cursor).inserted else { throw Self.invalidResponse }
            variables["cursor"] = cursor
        }
    }

    func objects(path: String, parameters: [String: String] = [:]) async throws -> [[String: Any]] {
        let data = try await api(path: path, parameters: parameters)
        guard let values = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw Self.invalidResponse }
        return values
    }

    func api(path: String, parameters: [String: String] = [:], extra: [String] = []) async throws -> Data {
        let arguments = parameters.sorted { $0.key < $1.key }.flatMap { ["--raw-field", "\($0.key)=\($0.value)"] }
        let output = try await reader.capture(
            ["api", path, "--hostname", "github.com", "--method", "GET"] + arguments + extra, for: .pullRequests
        )
        guard !output.truncated else { throw GitHubReader.ReadError.responseTooLarge }
        return output.bytes
    }

    private func graph(_ query: String, variables: [String: Any], beforeWrite: BeforeWrite? = nil) async throws -> [String: Any] {
        let response = try object(try await apiPost(path: "graphql", values: ["query": query, "variables": variables], beforeWrite: beforeWrite))
        guard response["errors"] == nil, let data = response["data"] as? [String: Any] else { throw Self.invalidResponse }
        return data
    }

    private func apiPost(path: String, values: [String: Any], beforeWrite: BeforeWrite?) async throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("input.json")
        try JSONSerialization.data(withJSONObject: values).write(to: file)
        if beforeWrite != nil { _ = try await reader.repository(matching: repository) }
        let output = try await reader.capture(
            ["api", path, "--hostname", "github.com", "--method", "POST", "--header", "Content-Type: application/json",
             "--input", file.path], for: .pullRequests, beforeLaunch: beforeWrite
        )
        guard !output.truncated else { throw GitHubReader.ReadError.responseTooLarge }
        return output.bytes
    }

    private func command(_ command: String, _ reference: GitHubPullRequestReference,
                         _ arguments: [String], beforeWrite: @escaping BeforeWrite) async throws {
        _ = try await reader.repository(matching: repository)
        _ = try await reader.capture(["pr", command, String(reference.number)] + repoFlag + arguments,
                                     for: .pullRequests, beforeLaunch: beforeWrite)
    }

    func endpoint(_ reference: GitHubPullRequestReference) -> String { "\(repoEndpoint)/pulls/\(reference.number)" }

    private func object(_ data: Data) throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Self.invalidResponse }
        return result
    }

    private func identity(_ object: [String: Any]) throws -> GitHubPullRequestReference {
        guard let url = object["html_url"] as? String,
              let reference = GitHubPullRequestReference(url: url), reference.repository == repository,
              object["number"] as? Int == reference.number else { throw Self.invalidResponse }
        return reference
    }

    private static func validSHA(_ sha: String) -> Bool { sha.wholeMatch(of: #/[0-9a-f]{40}/#) != nil }
    private static let headChanged = WorkspaceError("The pull request head does not match. Read it again before proceeding.")
    private static let invalidResponse = GitHubReader.ReadError.invalidResponse(.pullRequests)
}
