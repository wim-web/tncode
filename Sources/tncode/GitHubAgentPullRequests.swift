import CryptoKit
import Foundation

enum PullRequestTool: String, Decodable, CaseIterable {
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
    case linkBatch = "link_pull_requests"
    case unlink = "unlink_pull_request"
    case unlinkBatch = "unlink_pull_requests"
    case writeGuides = "write_pull_request_guides"
    case readGuide = "read_pull_request_guide"
    case listLinks = "list_thread_pull_requests"
    case watch = "watch_pull_request"
    case unwatch = "unwatch_pull_request"

    var needsApproval: Bool {
        switch self {
        case .list, .read, .logs, .listLinks, .readGuide: false
        default: true
        }
    }
}

struct PullRequestToolRequest: Decodable {
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    let name: String
    let argumentsJSON: String

    func arguments<T: Decodable>() throws -> T {
        guard argumentsJSON.utf8.count <= 1024 * 1024, !argumentsJSON.contains("\\u0000") else {
            throw WorkspaceError(String(localized: "Invalid GitHub tool arguments."))
        }
        return try JSONDecoder().decode(T.self, from: Data(argumentsJSON.utf8))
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

struct PullRequestToolTarget: Decodable {
    let url: String?
    let number: Int?
    let repository: String?
    let host: String?

    func reference(in checkout: GitHubRepository) throws -> GitHubPullRequestReference {
        if matches(checkout) {
            if let url, let reference = GitHubPullRequestReference(url: url.trimmingCharacters(in: .whitespacesAndNewlines)),
               reference.repository == checkout, reference.number <= Int32.max, number == nil || number == reference.number {
                return reference
            }
            if url == nil, let number, number <= Int32.max,
               let reference = GitHubPullRequestReference(repository: checkout, number: number) {
                return reference
            }
        }
        throw WorkspaceError("Use a pull request URL or positive number in \(checkout.slug).")
    }

    func matches(_ checkout: GitHubRepository) -> Bool {
        let hostname = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let slug = repository?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (hostname == nil || hostname == "github.com") && (slug == nil || slug == checkout.slug)
    }

    var suppliedIdentity: [String: Any] {
        ["host": host ?? "", "repository": repository ?? "", "number": number ?? 0, "url": url ?? ""]
    }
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
    let repository: String?
    let host: String?
    let urls: [String]?
    let states: [ThreadPullRequestState]?
    let pullRequests: [PullRequestToolTarget]?
    let title: String?
    let body: String?
    let base: String?
    let draft: Bool?
    let page: Int?
    let limit: Int?
    let state: String?
    let include: [String]?
    let includeResolved: Bool?
    let cursor: String?
    let query: String?
    let involvement: PullRequestInvolvement?
    let ready: Bool?
    let addLabels: [String]?
    let removeLabels: [String]?
    let requestReviewers: [String]?
    let verdict: String?
    let expectedHeadSha: String?
    let comments: [LineComment]?
    let method: String?
    let auto: Bool?
    let stack: Bool?
    let reviewThreadId: String?
    let resolved: Bool?
    let check: String?
    let tailLines: Int?
    let until: PullRequestWatchUntil?

    var target: PullRequestToolTarget { .init(url: url, number: number, repository: repository, host: host) }
}

struct GitHubAgentPullRequests {
    typealias BeforeWrite = @MainActor @Sendable () throws -> Void
    let reader: GitHubReader
    let repository: GitHubRepository

    var repoEndpoint: String { "repos/\(repository.slug)" }
    var repoFlag: [String] { ["--repo", repository.cliName] }

    func reference(for input: PullRequestToolArguments) async throws -> GitHubPullRequestReference {
        if input.url != nil || input.number != nil { return try input.target.reference(in: repository) }
        guard input.target.matches(repository) else {
            throw WorkspaceError("Use the checkout's GitHub repository \(repository.slug).")
        }
        let branch = try await currentBranch()
        let remote = try await upstream(of: branch)
        guard let reference = try await branchPullRequest(remote.branch, from: remote.repository) else {
            throw WorkspaceError("This checkout's branch has no open pull request in \(repository.slug).")
        }
        return reference
    }

    private func currentBranch() async throws -> String {
        guard let branch = try await GitWorkspace(path: reader.directory).currentBranch(),
              !branch.isEmpty else { throw WorkspaceError("Check out a named Git branch first.") }
        return branch
    }

    private func upstream(of branch: String) async throws -> (repository: GitHubRepository, branch: String) {
        let git = GitWorkspace(path: reader.directory)
        let ref = "refs/heads/" + branch
        let output = try await git.run([
            "for-each-ref", "--format=%(refname)%00%(upstream:remotename)%00%(upstream:remoteref)", "--", ref,
        ], outputLimit: 32 * 1024).output
        let rows = String(decoding: output.bytes, as: UTF8.self).split(separator: "\n")
        let upstream = rows.map { $0.split(separator: "\0", omittingEmptySubsequences: false) }
            .first { $0.count == 3 && $0[0] == ref }
        guard !output.truncated, let upstream else { throw WorkspaceError("Specify the pull request by number.") }
        let remotes = try await git.fetchRemotes()
        if upstream[1].isEmpty && upstream[2].isEmpty {
            guard remotes.count == 1 else {
                throw WorkspaceError("This branch has no upstream and the checkout has multiple remotes. Specify the PR by number.")
            }
            return (repository, branch)
        }
        let scope = "refs/heads/"
        guard upstream[2].hasPrefix(scope),
              let remote = remotes.first(where: { $0.name == upstream[1] }),
              let path = GitHubRepository.remotePath(remote.url, hosts: ["github.com"]),
              let source = GitHubRepository(remotePath: path) else {
            throw WorkspaceError("This branch's upstream is not a GitHub branch. Specify the PR by number.")
        }
        return (source, String(upstream[2].dropFirst(scope.count)))
    }

    func branchPullRequest(_ branch: String, from source: GitHubRepository? = nil) async throws
        -> GitHubPullRequestReference? {
        let source = source ?? repository
        let owner = String(source.slug.split(separator: "/")[0])
        let items = try await objects(path: repoEndpoint + "/pulls", parameters: ["state": "open", "head": "\(owner):\(branch)"])
        let matches = items.filter { item in
            guard let head = item["head"] as? [String: Any], let ref = head["ref"] as? String,
                  ref.utf8.elementsEqual(branch.utf8),
                  let repo = head["repo"] as? [String: Any], let slug = repo["full_name"] as? String else { return false }
            return slug.lowercased() == source.slug
        }
        guard matches.count <= 1 else { throw WorkspaceError("This branch has multiple open pull requests. Specify one by number.") }
        return try matches.first.map(identity)
    }

    struct BranchPullRequest {
        let reference: GitHubPullRequestReference
        let isOpen: Bool
        let updatedAt: String
    }

    /// T3 Code's findLatestPrForHeadContext reads every state: a branch keeps its pull request after it merges.
    func branchPullRequests(_ branch: String, from source: GitHubRepository) async throws -> [BranchPullRequest] {
        let owner = String(source.slug.split(separator: "/")[0])
        let items = try await objects(path: repoEndpoint + "/pulls", parameters: [
            "state": "all", "head": "\(owner):\(branch)", "sort": "updated", "direction": "desc", "per_page": "20",
        ])
        return try items.filter { item in
            guard let head = item["head"] as? [String: Any], let ref = head["ref"] as? String,
                  ref.utf8.elementsEqual(branch.utf8),
                  let repo = head["repo"] as? [String: Any], let slug = repo["full_name"] as? String else { return false }
            return slug.lowercased() == source.slug
        }.map { item in
            BranchPullRequest(reference: try identity(item), isOpen: item["state"] as? String == "open",
                              updatedAt: item["updated_at"] as? String ?? "")
        }
    }

    private struct ListCursor: Codable {
        let repository: String
        let state: GitHubStateFilter
        let involvement: PullRequestInvolvement
        let query: String
        let after: String
    }

    func list(_ input: PullRequestToolArguments) async throws -> [String: Any] {
        if input.page != nil {
            guard input.cursor == nil, input.query == nil, input.involvement == nil else {
                throw WorkspaceError("Use cursor pagination for a filtered pull request list.")
            }
            return try await listByPage(input)
        }
        guard let state = GitHubStateFilter(rawValue: input.state ?? "open"),
              (1...100).contains(input.limit ?? 30), (input.query?.count ?? 0) <= 200 else {
            throw WorkspaceError("Invalid pull request list options.")
        }
        let involvement = input.involvement ?? .all
        let text = input.query ?? ""
        let query = try PullRequestListQuery(.init(involvement: involvement, state: state, text: text))
        guard query.repositories.isEmpty || query.repositories.contains(repository.slug) else {
            throw WorkspaceError("Search only the checkout's GitHub repository.")
        }
        let cursor = try input.cursor.map { try Self.decodeCursor(ListCursor.self, $0) }
        if let cursor {
            guard cursor.repository == repository.slug, cursor.state == state, cursor.involvement == involvement,
                  cursor.query == text, !cursor.after.isEmpty, !cursor.after.utf8.contains(0) else { throw Self.invalidCursor }
        }
        let viewer = try await query.needsViewer ? reader.pullRequestListViewer() : ""
        let page = try await reader.pullRequestList(query, in: repository, viewer: viewer, after: cursor?.after,
                                                    pageSize: input.limit ?? 30)
        let items = page.entries.map { entry -> [String: Any] in
            let details = entry.details
            return Self.identity(entry.reference).merging([
                "title": details.title, "state": details.state.lowercased(), "author": details.author?.login as Any? ?? NSNull(),
                "headBranch": details.headRefName, "baseBranch": details.baseRefName, "isDraft": details.isDraft,
                "draft": details.isDraft, "updatedAt": details.updatedAt,
                "reviewDecision": details.reviewDecision.flatMap(Self.reviewDecision) as Any? ?? NSNull(),
                "checksState": details.checkState.map(Self.checkState) as Any? ?? NSNull(),
            ]) { _, value in value }
        }
        let next = try page.nextCursor.map {
            try Self.encodeCursor(ListCursor(repository: repository.slug, state: state, involvement: involvement,
                                             query: text, after: $0))
        }
        return ["repository": repository.slug, "items": items, "pullRequests": items,
                "nextCursor": next as Any? ?? NSNull(), "truncated": next != nil]
    }

    private static func reviewDecision(_ state: String) -> String? {
        switch state {
        case "APPROVED": "approved"
        case "CHANGES_REQUESTED": "changes-requested"
        case "REVIEW_REQUIRED": "review-required"
        default: nil
        }
    }

    private static func checkState(_ state: String) -> String {
        switch state {
        case "SUCCESS": "passing"
        case "FAILURE", "ERROR": "failing"
        default: "pending"
        }
    }

    private func listByPage(_ input: PullRequestToolArguments) async throws -> [String: Any] {
        let state = input.state ?? "open"
        guard ["open", "closed", "merged", "all"].contains(state) else {
            throw WorkspaceError("Invalid pull request state.")
        }
        let page = max(1, min(Int(Int32.max), input.page ?? 1))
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

    private struct ReadCursor: Codable {
        let reference: GitHubPullRequestReference
        let head: String
        let positions: [String: Int]
        let includeResolved: Bool
        var diffDigest: String? = nil
    }

    func read(_ reference: GitHubPullRequestReference, input: PullRequestToolArguments) async throws
        -> (value: [String: Any], details: GitHubPullRequestDetails) {
        let details = try await reader.linkedPullRequestDetails(for: reference, includeMergeability: true)
        let cursor = try input.cursor.map { try Self.decodeCursor(ReadCursor.self, $0) }
        let validSections = Set(["body", "checks", "comments", "reviews", "threads", "files", "commits", "diff"])
        let include = cursor.map { Set($0.positions.keys) } ?? Set(input.include ?? [])
        guard include.isSubset(of: validSections) else { throw WorkspaceError("Unknown pull request read section.") }
        if let cursor {
            guard cursor.reference == reference, cursor.head == details.headOID, !cursor.positions.isEmpty,
                  !include.contains("body"), !include.contains("checks"),
                  cursor.positions.values.allSatisfy({ (0...Int(Int32.max)).contains($0) }) else {
                throw Self.invalidCursor
            }
        }
        var result = representation(details)
        if include.contains("checks") { result["checkRuns"] = result["checks"] }
        let includeResolved = cursor?.includeResolved ?? input.includeResolved ?? false
        func continuation(_ positions: [String: Int], digest: String? = nil) throws -> Any {
            if positions.isEmpty { return NSNull() }
            return try Self.encodeCursor(ReadCursor(reference: reference, head: details.headOID, positions: positions,
                                                    includeResolved: includeResolved, diffDigest: digest))
        }

        if !include.isDisjoint(with: ["threads", "comments"]) {
            let activity = try await reader.pullRequestActivity(for: details)
            let threads = activity.entries.compactMap { entry -> GitHubPullRequestActivity.Thread? in
                guard case .thread(let thread) = entry else { return nil }
                return thread
            }
            result["unresolvedThreads"] = threads.count { !$0.isResolved }
            var conversation: [String: Any] = [:]
            var positions: [String: Int] = [:]
            if include.contains("threads") {
                let start = cursor?.positions["threads"] ?? 0
                let visible = threads.dropFirst(start).enumerated().lazy.filter { includeResolved || !$0.element.isResolved }
                let page = Array(visible.prefix(11))
                let rows = page.prefix(10).map { _, thread -> [String: Any] in
                    ["id": thread.id, "path": thread.path, "line": thread.line as Any? ?? NSNull(),
                     "isResolved": thread.isResolved, "isOutdated": thread.isOutdated,
                     "comments": thread.comments.prefix(6).map { Self.commentRow($0, bodyLimit: 2_048) },
                     "moreComments": thread.comments.count > 6]
                }
                conversation["reviewThreads"] = rows
                result["threads"] = rows
                if page.count > 10 { positions["threads"] = start + page[10].offset }
            }
            if include.contains("comments") {
                let comments = activity.entries.flatMap { entry -> [(GitHubPullRequestActivity.Comment, String?)] in
                    switch entry {
                    case .comment(let comment): [(comment, nil)]
                    case .thread(let thread): thread.comments.map { ($0, thread.path) }
                    default: []
                    }
                }.sorted { ($0.0.date, $0.0.id) < ($1.0.date, $1.0.id) }
                let start = cursor?.positions["comments"] ?? 0
                let page = comments.dropFirst(start).prefix(20).map { Self.commentRow($0, path: $1) }
                conversation["comments"] = page
                result["comments"] = page
                if start + page.count < comments.count { positions["comments"] = start + page.count }
            }
            conversation["truncated"] = !positions.isEmpty
            conversation["nextCursor"] = try continuation(positions)
            result["conversation"] = conversation
        }
        if include.contains("diff") {
            let output = try await reader.capture(["pr", "diff", String(reference.number)] + repoFlag, for: .pullRequests)
            let digest = Data(SHA256.hash(data: output.bytes)).base64EncodedString()
            guard cursor?.diffDigest == nil || cursor?.diffDigest == digest else { throw Self.invalidCursor }
            let patch = String(decoding: output.bytes, as: UTF8.self)
            let offset = cursor?.positions["diff"] ?? 0
            let bytes = patch.utf8.dropFirst(offset)
            let end = bytes.dropFirst(96 * 1024).firstIndex { $0 & 0xc0 != 0x80 } ?? bytes.endIndex
            let chunk = bytes[..<end]
            let more = end != bytes.endIndex
            let next = try continuation(more ? ["diff": offset + chunk.count] : [:], digest: digest)
            result["diff"] = ["patch": String(decoding: chunk, as: UTF8.self),
                              "truncated": more || output.truncated, "nextCursor": next]
        }
        for section in ["reviews", "files", "commits"] where include.contains(section) {
            let page = cursor?.positions[section] ?? 1
            guard page > 0 else { throw Self.invalidCursor }
            let items = try await objects(path: endpoint(reference) + "/" + section,
                                          parameters: ["page": String(page), "per_page": "10"])
            result[section] = items
            result[section + "NextCursor"] = try continuation(items.count == 10 ? [section: page + 1] : [:])
        }
        if !include.isDisjoint(with: ["diff", "files", "commits", "reviews", "threads", "comments"]) {
            let current = try await reader.linkedPullRequestDetails(for: reference)
            guard current.headOID == details.headOID, current.baseRef == details.baseRef else { throw Self.headChanged }
        }
        return (result, details)
    }

    private static func commentRow(_ comment: GitHubPullRequestActivity.Comment, path: String? = nil,
                                   bodyLimit: Int = 8_192) -> [String: Any] {
        let kind = switch comment.kind {
        case .discussion: "issue-comment"
        case .inline: "review-comment"
        case .review: "review"
        }
        return ["id": comment.id, "kind": kind, "author": comment.author?.login as Any? ?? NSNull(),
                "createdAt": ISO8601DateFormatter().string(from: comment.date), "path": path as Any? ?? NSNull(),
                "reviewState": comment.state as Any? ?? NSNull(),
                "body": String(decoding: comment.body.utf8.prefix(bodyLimit), as: UTF8.self),
                "bodyTruncated": comment.body.utf8.count > bodyLimit]
    }

    static func identity(_ reference: GitHubPullRequestReference) -> [String: Any] {
        ["host": "github.com", "repository": reference.repository.slug, "number": reference.number,
         "url": reference.url.absoluteString]
    }

    func representation(_ details: GitHubPullRequestDetails) -> [String: Any] {
        Self.identity(details.reference).merging([
            "title": details.pullRequest.title, "body": details.body, "state": details.pullRequest.state.lowercased(),
            "draft": details.pullRequest.isDraft, "isDraft": details.pullRequest.isDraft,
            "author": details.pullRequest.author?.login as Any? ?? NSNull(),
            "headSha": details.headOID, "head": details.headRef, "headBranch": details.headRef,
            "base": details.baseRef, "baseBranch": details.baseRef, "mergeability": details.mergeability ?? "UNKNOWN",
            "checksSummary": ["passed": details.checks.count { $0.phase == .completed },
                              "pending": details.checks.count { [.unknown, .pending, .actionRequired].contains($0.phase) },
                              "failed": details.checks.filter(\.hasFailureLog).map(\.name)] as [String: Any],
            "checks": details.checks.map { check in
                ["name": check.name, "status": check.status, "workflow": check.workflowName as Any? ?? NSNull(),
                 "url": check.url?.absoluteString as Any? ?? NSNull()]
            },
        ]) { _, value in value }
    }

    struct CreateTarget {
        let branch: String
        let head: String
        let base: String
        /// What the description's commits and diff are read against (`resolvePrBase`'s `baseRef`).
        let baseRef: String
        let remote: String
    }

    func createTarget(_ input: PullRequestToolArguments) async throws -> CreateTarget {
        try await createTarget(base: input.base)
    }

    /// The checkout's branch and commit, the base and the GitHub remote to push to. Without an explicit base the
    /// pull request targets T3 Code's `resolvePrBase`: the branch the checkout's branch was cut from when it was
    /// recorded, else the repository's default branch. Thread details' Git actions open their pull requests through
    /// this too.
    func createTarget(base explicit: String?) async throws -> CreateTarget {
        let branch = try await currentBranch()
        let git = GitWorkspace(path: reader.directory)
        guard let head = try await git.headObjectID(), Self.validSHA(head) else {
            throw WorkspaceError("Commit to the branch before creating a pull request.")
        }
        let allRemotes = try await git.fetchRemotes()
        let base: GitPullRequestBase
        if let explicit {
            guard branch != explicit, !explicit.isEmpty else {
                throw WorkspaceError("Select a base branch different from the checkout's branch.")
            }
            base = GitPullRequestBase(branch: explicit, ref: explicit)
        } else {
            base = try await pullRequestBase(branch: branch, git: git, remotes: allRemotes)
        }
        let remotes = allRemotes.filter { remote in
            GitHubRepository.remotePath(remote.url, hosts: ["github.com"]).flatMap(GitHubRepository.init(remotePath:)) == repository
        }
        guard let remote = remotes.first(where: { $0.name == "origin" }) ?? remotes.first else {
            throw GitHubReader.ReadError.repositoryChanged
        }
        return CreateTarget(branch: branch, head: head, base: base.branch, baseRef: base.ref, remote: remote.name)
    }

    /// `resolvePrBase` for the checkout's branch, refused as T3 Code's `ensurePrHeadIsNotBase` refuses it when the
    /// branch is its own base and has no open pull request to return.
    func pullRequestBase(branch: String, git: GitWorkspace, remotes: [(name: String, url: String)]? = nil) async throws
        -> GitPullRequestBase {
        var remotes = remotes ?? []
        if remotes.isEmpty { remotes = try await git.fetchRemotes() }
        // A branch that tracks a fork's branch is not compared with its upstream.
        var crossRepository = false
        if let name = try await git.configValue("branch.\(branch).remote"), name != ".",
           let url = remotes.first(where: { $0.name == name })?.url,
           let tracked = GitHubRepository.remotePath(url, hosts: ["github.com"]).flatMap(GitHubRepository.init(remotePath:)) {
            crossRepository = tracked != repository
        }
        let base = try await git.pullRequestBase(branch: branch, crossRepository: crossRepository) {
            struct Repo: Decodable { struct Branch: Decodable { let name: String }; let defaultBranchRef: Branch }
            let repo: Repo? = try? await reader.read(["repo", "view", repository.cliName, "--json", "defaultBranchRef"],
                                                     for: .pullRequests)
            return repo?.defaultBranchRef.name
        }
        if base.branch == branch, try await branchPullRequest(branch) == nil {
            throw WorkspaceError(String(localized: "\(base.branch) is the base branch. Check out a feature branch to create a PR."))
        }
        return base
    }

    func create(_ input: PullRequestToolArguments, target: CreateTarget, beforeWrite: @escaping BeforeWrite)
        async throws -> (GitHubPullRequestDetails, created: Bool) {
        guard let title = input.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let body = input.body else { throw WorkspaceError("The pull request needs a title and body.") }
        return try await create(title: title, body: body, draft: input.draft == true, target: target, beforeWrite: beforeWrite)
    }

    /// Pushes the target's commit to its branch and opens the pull request, or returns the branch's open one.
    func create(title: String, body: String, draft: Bool, target: CreateTarget, beforeWrite: @escaping BeforeWrite)
        async throws -> (GitHubPullRequestDetails, created: Bool) {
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
                                     "head": target.branch, "draft": draft]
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

    func mergeStack(for reference: GitHubPullRequestReference, input: PullRequestToolArguments) async throws
        -> GitHubPullRequestStack {
        let head = try expectedHead(input)
        guard let stack = try await reader.pullRequestStack(for: reference) else {
            throw WorkspaceError("GitHub has no mergeable stack for this pull request.")
        }
        guard stack.selected.headOID == head else { throw Self.headChanged }
        guard stack.canMergeLayers else { throw GitHubStackError.unavailable }
        return stack
    }

    func mutate(_ tool: PullRequestTool, reference: GitHubPullRequestReference, input: PullRequestToolArguments,
                stack: GitHubPullRequestStack?, beforeWrite: @escaping BeforeWrite) async throws
        -> (value: [String: Any], details: GitHubPullRequestDetails) {
        let details = try await reader.linkedPullRequestDetails(for: reference)
        switch tool {
        case .update:
            try await update(details, input: input, beforeWrite: beforeWrite)
        case .review:
            try await review(details, input: input, beforeWrite: beforeWrite)
            return (representation(details), details)
        case .respond:
            let outcome = try await respond(details, input: input, beforeWrite: beforeWrite)
            return (representation(details).merging(outcome) { _, value in value }, details)
        case .merge:
            try await merge(details, input: input, stack: stack, beforeWrite: beforeWrite)
        default:
            throw WorkspaceError("Unknown pull request write.")
        }
        let current = try await reader.linkedPullRequestDetails(for: reference, includeMergeability: true)
        return (representation(current), current)
    }

    private func expectedHead(_ input: PullRequestToolArguments) throws -> String {
        guard let sha = input.expectedHeadSha?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              Self.validSHA(sha) else { throw Self.headChanged }
        return sha
    }

    private func merge(_ details: GitHubPullRequestDetails, input: PullRequestToolArguments,
                       stack: GitHubPullRequestStack?, beforeWrite: @escaping BeforeWrite) async throws {
        let head = try expectedHead(input)
        guard head == details.headOID.lowercased() else { throw Self.headChanged }
        _ = try await reader.repository(matching: repository)
        if let stack {
            guard let method = GitHubStackMergeMethod(rawValue: input.method ?? "squash") else {
                throw WorkspaceError("Invalid merge method.")
            }
            _ = try await reader.runPullRequestStackAction(input.auto == true ? .enableAutoMerge(method) : .merge(method),
                                                           stack: stack, shownHead: head, requireCheckout: true,
                                                           beforeWrite: beforeWrite)
            return
        }
        guard let method = GitHubPullRequestMergeMethod(rawValue: (input.method ?? "squash").uppercased()) else {
            throw WorkspaceError("Invalid merge method.")
        }
        let lifecycle = try await reader.pullRequestLifecycle(for: details.reference)
        guard lifecycle.matches(details) else { throw Self.headChanged }
        let action: GitHubPullRequestAction
        if input.auto == true, lifecycle.pullRequest.isMergeQueueEnabled {
            action = .enqueue
        } else if input.auto == true, !lifecycle.actions.contains(.merge(method)) {
            action = .enableAutoMerge(method)
        } else {
            action = .merge(method)
        }
        _ = try await reader.performPullRequestAction(action, on: lifecycle, requireCheckout: true, beforeWrite: beforeWrite)
    }

    private func update(_ details: GitHubPullRequestDetails, input: PullRequestToolArguments,
                        beforeWrite: @escaping BeforeWrite) async throws {
        let reference = details.reference
        var flags: [String] = []
        if let title = input.title?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !title.isEmpty else { throw WorkspaceError("Enter a pull request title.") }
            if title != details.pullRequest.title { flags.append("--title=" + title) }
        }
        if let body = input.body, body != details.body { flags.append("--body=" + body) }
        for (flag, names) in [("add-label", input.addLabels), ("remove-label", input.removeLabels), ("add-reviewer", input.requestReviewers)] {
            guard let names else { continue }
            guard (1...25).contains(names.count) else { throw WorkspaceError("Pass between 1 and 25 names.") }
            for name in names {
                let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty, !value.contains(",") else { throw WorkspaceError("Pass each label or reviewer as a separate name.") }
                flags.append("--\(flag)=\(value)")
            }
        }
        guard input.state == nil || ["open", "closed"].contains(input.state ?? ""),
              !flags.isEmpty || input.title != nil || input.body != nil || input.ready != nil || input.state != nil else {
            throw WorkspaceError("Specify the pull request fields to update.")
        }
        if input.state == "open", details.pullRequest.state == "CLOSED" {
            try await lifecycleAction(.reopen, on: reference, beforeWrite: beforeWrite)
        }
        if !flags.isEmpty { try await command("edit", reference, flags, beforeWrite: beforeWrite) }
        if let ready = input.ready, ready == details.pullRequest.isDraft {
            try await lifecycleAction(ready ? .ready : .draft, on: reference, beforeWrite: beforeWrite)
        }
        if input.state == "closed", details.pullRequest.state == "OPEN" {
            try await lifecycleAction(.close, on: reference, beforeWrite: beforeWrite)
        }
    }

    private func lifecycleAction(_ action: GitHubPullRequestAction, on reference: GitHubPullRequestReference,
                                 beforeWrite: @escaping BeforeWrite) async throws {
        _ = try await reader.repository(matching: repository)
        let lifecycle = try await reader.pullRequestLifecycle(for: reference)
        _ = try await reader.performPullRequestAction(action, on: lifecycle, requireCheckout: true, beforeWrite: beforeWrite)
    }

    private func review(_ details: GitHubPullRequestDetails, input: PullRequestToolArguments,
                        beforeWrite: @escaping BeforeWrite) async throws {
        let verdicts: [String: GitHubPullRequestReviewVerdict] = [
            "approve": .approve, "request-changes": .requestChanges, "comment": .comment,
        ]
        guard let name = input.verdict, let verdict = verdicts[name], (input.comments?.count ?? 0) <= 50 else {
            throw WorkspaceError("Invalid review verdict or too many inline comments.")
        }
        if verdict == .approve || input.expectedHeadSha != nil {
            guard try expectedHead(input) == details.headOID.lowercased() else { throw Self.headChanged }
        }
        let comments = try (input.comments ?? []).map { comment -> PullRequestLineComment in
            guard comment.side == nil || comment.side == "new" || comment.side == "old" else {
                throw WorkspaceError("Invalid inline review side.")
            }
            let side: PullRequestLineComment.Side = comment.side == "old" ? .left : .right
            return .init(id: UUID(), headOID: details.headOID, path: comment.path, line: comment.line, side: side,
                         startLine: comment.startLine, startSide: comment.startLine.map { _ in side }, body: comment.body)
        }
        _ = try await reader.repository(matching: repository)
        let target = try await reader.pullRequestActivityTarget(for: details)
        try await reader.submitPullRequestReview(verdict, body: input.body ?? "", comments: comments,
                                                 details: details, expected: target, requireCheckout: true,
                                                 beforeWrite: beforeWrite)
    }

    private func respond(_ details: GitHubPullRequestDetails, input: PullRequestToolArguments,
                         beforeWrite: @escaping BeforeWrite) async throws -> [String: Any] {
        let body = input.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        let thread = input.reviewThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (input.resolved == nil || thread?.isEmpty == false),
              (input.body == nil || body?.isEmpty == false), (input.reviewThreadId == nil || thread?.isEmpty == false),
              body != nil || input.resolved != nil else {
            throw WorkspaceError("Provide a reply or a review thread ID with its resolution.")
        }
        _ = try await reader.repository(matching: repository)
        let target = try await reader.pullRequestActivityTarget(for: details)
        if let body {
            let change = thread.map { GitHubPullRequestActivityChange.reply(threadID: $0, body: body) } ?? .comment(body)
            try await reader.writePullRequestActivity(change, details: details, expected: target, requireCheckout: true,
                                                      beforeWrite: beforeWrite)
        }
        if let thread, let resolved = input.resolved {
            do {
                _ = try await reader.repository(matching: repository)
                try await reader.writePullRequestActivity(.setResolved(threadID: thread, resolved: resolved),
                                                          details: details, expected: target, requireCheckout: true,
                                                          beforeWrite: beforeWrite)
            } catch is CancellationError {
                throw CancellationError()
            } catch where body != nil {
                throw WorkspaceError("The reply was posted, but changing its resolution failed. Retry without body. \(error.localizedDescription)")
            }
        }
        return ["replied": body != nil, "resolved": input.resolved as Any? ?? NSNull()]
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
            var result: [String: Any] = ["name": check.name, "url": check.url?.absoluteString as Any? ?? NSNull(),
                                         "detail": NSNull()]
            if beforeRerun == nil {
                result["log"] = NSNull()
                result["truncated"] = false
            }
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
        return Self.identity(reference).merging(["checks": results]) { _, value in value }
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
    static func encodeCursor<Value: Encodable>(_ cursor: Value) throws -> String {
        try JSONEncoder().encode(cursor).base64EncodedString()
    }

    static func decodeCursor<Value: Decodable>(_ type: Value.Type, _ cursor: String) throws -> Value {
        guard cursor.utf8.count <= 4096, let data = Data(base64Encoded: cursor),
              let value = try? JSONDecoder().decode(Value.self, from: data) else { throw invalidCursor }
        return value
    }

    static let invalidCursor = WorkspaceError("Pass a nextCursor from this pull request tool's previous result.")
    private static let headChanged = WorkspaceError("The pull request head does not match. Read it again before proceeding.")
    private static let invalidResponse = GitHubReader.ReadError.invalidResponse(.pullRequests)
}
